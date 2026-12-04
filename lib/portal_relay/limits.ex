defmodule PortalRelay.Limits do
  @moduledoc """
  Per-IP limits: open WebSockets and the upgrade rate.

  Two public ETS tables, owned by this process. `connections` counts the open
  sockets of each IP. The process monitors every counted socket and takes it
  off the count when it ends, however it ends. `buckets` holds a token bucket
  per IP for upgrades. A periodic sweep drops buckets that have refilled, so
  the table stays as small as the set of recent clients.

  The checks run in the caller's process, without a call to this one. Two
  upgrades racing from one IP can pass one past a limit. That's fine for a
  limit meant to stop floods.

  Callers key the limits by `key/1`: one client usually holds a whole IPv6
  /64 and can use a fresh address from it for every connection.
  """
  use GenServer

  @connections :portal_relay_connections
  @buckets :portal_relay_buckets
  @sweep_every 60_000

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The address the limits count `ip` under: an IPv6 address's /64 (its first
  four groups, the rest zero), an IPv4 or IPv4-mapped address as it is.
  """
  @spec key(:inet.ip_address()) :: :inet.ip_address()
  def key({0, 0, 0, 0, 0, 0xFFFF, _high, _low} = mapped), do: mapped
  def key({a, b, c, d, _e, _f, _g, _h}), do: {a, b, c, d, 0, 0, 0, 0}
  def key(ipv4), do: ipv4

  @doc """
  Counts the calling process as an open socket from `ip`. Returns `:ok`, or
  `:over_limit` (and counts nothing) when `ip` already has `max` open.
  A process is counted once, whatever it calls.
  """
  @spec track_connection(:inet.ip_address(), pos_integer()) :: :ok | :over_limit
  def track_connection(ip, max) do
    if Process.get(__MODULE__) do
      :ok
    else
      case :ets.update_counter(@connections, ip, {2, 1}, {ip, 0}) do
        count when count > max ->
          :ets.update_counter(@connections, ip, {2, -1})
          :over_limit

        _count ->
          Process.put(__MODULE__, ip)
          GenServer.cast(__MODULE__, {:monitor, self(), ip})
          :ok
      end
    end
  end

  @doc """
  Takes an upgrade token from `ip`'s bucket: `:ok`, or `:rate_limited` when it
  is empty. The bucket holds `burst` tokens and refills `per_minute` a minute.
  """
  @spec take_upgrade_token(:inet.ip_address(), pos_integer(), pos_integer()) ::
          :ok | :rate_limited
  def take_upgrade_token(ip, burst, per_minute) do
    now = System.monotonic_time(:millisecond)

    tokens =
      case :ets.lookup(@buckets, ip) do
        [{^ip, tokens, at, _full_at}] -> min(burst, tokens + (now - at) * per_minute / 60_000)
        [] -> burst
      end

    full_at = now + ceil((burst - tokens + 1) * 60_000 / per_minute)

    if tokens >= 1 do
      :ets.insert(@buckets, {ip, tokens - 1, now, full_at})
      :ok
    else
      :ets.insert(@buckets, {ip, tokens, now, full_at})
      :rate_limited
    end
  end

  @doc "Open sockets across every IP."
  @spec connection_count() :: non_neg_integer()
  def connection_count, do: :ets.foldl(fn {_ip, count}, sum -> sum + count end, 0, @connections)

  @impl GenServer
  def init(nil) do
    :ets.new(@connections, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@buckets, [:named_table, :public, :set, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_every)
    {:ok, nil}
  end

  @impl GenServer
  def handle_cast({:monitor, pid, ip}, state) do
    # A socket that already ended still gets its :DOWN (reason :noproc).
    :erlang.monitor(:process, pid, tag: {:closed, ip})
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({{:closed, ip}, _ref, :process, _pid, _reason}, state) do
    if :ets.update_counter(@connections, ip, {2, -1}) <= 0 do
      :ets.delete_object(@connections, {ip, 0})
    end

    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@buckets, [{{:_, :_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    Process.send_after(self(), :sweep, @sweep_every)
    {:noreply, state}
  end
end
