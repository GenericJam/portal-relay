defmodule PortalRelay.Socket do
  @moduledoc """
  One relay WebSocket: a room's host or one of its guests.

  The host's connection process is the room. It registers the room id in
  `PortalRelay.Rooms` (a unique `Registry`), so a second host for the same id
  is refused with 4009, and the room is gone the moment the host process is.
  The host keeps the guests by peer id, from 1 up, and monitors each one.

  A guest looks the room up, asks the host to let it in, and waits for its
  peer id. It monitors the host, so it learns the room closed even when the
  host process dies without a word.

  Frames go process to process as messages. Binaries this size are shared,
  not copied, so a broadcast costs one message per guest. The relay never
  opens a payload: it reads or rewrites the 4-byte envelope only.

  Every socket is pinged every `ping_interval_ms`. One that has sent nothing,
  not even a pong, for `silence_timeout_ms` is dropped at once. For a host
  that frees its room id, so a reconnecting host can claim it again.
  """
  @behaviour WebSock

  require Logger

  @rooms PortalRelay.Rooms

  # How long a guest waits for the host to let it in.
  @join_timeout 5_000

  # Messages a guest may have queued before the host drops it. A guest that
  # can't keep up would otherwise hold every frame the host broadcasts.
  @max_guest_backlog 256

  @room_closed ~s({"t":"room-closed"})

  @doc """
  The socket state for a new connection to `room` as `role` (`:host` or
  `:guest`). Runs in the connection process before the upgrade response, and
  a host claims its room here: once a host sees the upgrade succeed, its room
  exists, and a guest it sends the link to can't arrive too early.
  """
  @spec open(String.t(), :host | :guest, PortalRelay.Config.t()) :: map()
  def open(room, role, config) do
    %{
      room: room,
      role: role,
      config: config,
      last_seen: now(),
      # Host only.
      registered: role == :host and match?({:ok, _owner}, Registry.register(@rooms, room, nil)),
      guests: %{},
      monitors: %{},
      next_peer: 1,
      guestless_since: now(),
      # Guest only.
      host: nil,
      host_monitor: nil,
      peer: nil
    }
  end

  @impl WebSock
  def init(%{role: :host, registered: true} = state) do
    Logger.debug("room #{tag(state.room)} opened")
    {:ok, schedule_tick(state)}
  end

  def init(%{role: :host} = state),
    do: {:stop, :normal, {4009, "a host is already connected for this room"}, state}

  def init(%{role: :guest} = state) do
    case Registry.lookup(@rooms, state.room) do
      [{host, _value}] -> join(host, state)
      [] -> {:stop, :normal, {4004, "no such room"}, state}
    end
  end

  # The guest blocks here until the host answers. Nothing else can reach this
  # socket before it has a peer id, so nothing needs buffering.
  defp join(host, state) do
    monitor = Process.monitor(host)
    send(host, {:relay_join, self(), monitor})

    receive do
      {:relay_joined, ^monitor, peer} ->
        {:ok, schedule_tick(%{state | host: host, host_monitor: monitor, peer: peer})}

      {:relay_full, ^monitor} ->
        Process.demonitor(monitor, [:flush])
        {:stop, :normal, {4029, "room is full"}, state}

      {:DOWN, ^monitor, :process, _host, _reason} ->
        {:stop, :normal, {4004, "no such room"}, state}
    after
      @join_timeout ->
        Process.demonitor(monitor, [:flush])
        {:stop, :normal, {1013, "try again later"}, state}
    end
  end

  @impl WebSock
  def handle_in({<<0::32, _payload::binary>> = data, opcode: :binary}, %{role: :host} = state) do
    Enum.each(state.guests, fn {_peer, {guest, _monitor}} -> deliver(guest, data) end)
    {:ok, seen(state)}
  end

  def handle_in({<<peer::32, _payload::binary>> = data, opcode: :binary}, %{role: :host} = state) do
    case state.guests do
      %{^peer => {guest, _monitor}} -> deliver(guest, data)
      _gone -> :ok
    end

    {:ok, seen(state)}
  end

  def handle_in({<<_peer::32, payload::binary>>, opcode: :binary}, %{role: :guest} = state) do
    send(state.host, {:relay_from_guest, state.peer, payload})
    {:ok, seen(state)}
  end

  # Frames shorter than an envelope, and TEXT, which clients never send.
  def handle_in(_frame, state), do: {:ok, seen(state)}

  @impl WebSock
  def handle_control(_ping_or_pong, state), do: {:ok, seen(state)}

  @impl WebSock
  def handle_info({:relay_from_guest, peer, payload}, %{role: :host} = state),
    do: {:push, {:binary, [<<peer::32>>, payload]}, state}

  def handle_info({:relay_to_guest, data}, %{role: :guest} = state),
    do: {:push, {:binary, data}, state}

  def handle_info({:relay_join, guest, ref}, %{role: :host} = state) do
    if map_size(state.guests) >= state.config.max_guests do
      send(guest, {:relay_full, ref})
      {:ok, state}
    else
      peer = state.next_peer
      monitor = Process.monitor(guest)
      send(guest, {:relay_joined, ref, peer})

      state = %{
        state
        | guests: Map.put(state.guests, peer, {guest, monitor}),
          monitors: Map.put(state.monitors, monitor, peer),
          next_peer: peer + 1
      }

      {:push, {:text, control("peer-joined", peer)}, state}
    end
  end

  def handle_info({:relay_leave, peer, guest}, %{role: :host} = state) do
    case state.guests do
      %{^peer => {^guest, monitor}} ->
        Process.demonitor(monitor, [:flush])
        drop_guest(state, monitor, peer)

      _gone ->
        {:ok, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{role: :host} = state) do
    case state.monitors do
      %{^monitor => peer} -> drop_guest(state, monitor, peer)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{host_monitor: monitor} = state),
    do: room_closed(state)

  def handle_info(:relay_room_closed, %{role: :guest} = state), do: room_closed(state)

  def handle_info(:relay_tick, state) do
    now = now()

    cond do
      now - state.last_seen >= state.config.silence_timeout_ms ->
        # Closes the socket and ends the process without waiting on a peer
        # that stopped answering. Terminate frees the room first.
        {:stop, {:shutdown, :silent}, {1001, "no pong"}, state}

      idle?(state, now) ->
        Logger.debug("room #{tag(state.room)} idle, closing")
        {:stop, :normal, {1001, "room idle"}, state}

      true ->
        {:push, {:ping, ""}, schedule_tick(state)}
    end
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl WebSock
  def terminate(_reason, %{role: :host, registered: true} = state) do
    # Unregister before the close handshake, which can take a while: a
    # reconnecting host must not meet its own old socket.
    Registry.unregister(@rooms, state.room)
    Enum.each(state.guests, fn {_peer, {guest, _monitor}} -> send(guest, :relay_room_closed) end)
    Logger.debug("room #{tag(state.room)} closed")
  end

  def terminate(_reason, %{role: :guest, host: host} = state) when is_pid(host),
    do: send(host, {:relay_leave, state.peer, self()})

  def terminate(_reason, _state), do: :ok

  defp drop_guest(state, monitor, peer) do
    guests = Map.delete(state.guests, peer)

    state = %{
      state
      | guests: guests,
        monitors: Map.delete(state.monitors, monitor),
        guestless_since: if(guests == %{}, do: now(), else: state.guestless_since)
    }

    {:push, {:text, control("peer-left", peer)}, state}
  end

  defp room_closed(state) do
    Process.demonitor(state.host_monitor, [:flush])

    {:stop, :normal, {4001, "room closed"}, {:text, @room_closed},
     %{state | host: nil, host_monitor: nil}}
  end

  defp deliver(guest, data) do
    case Process.info(guest, :message_queue_len) do
      {:message_queue_len, backlog} when backlog > @max_guest_backlog ->
        Logger.info("dropped a guest that fell behind")
        Process.exit(guest, :kill)

      _alive_or_gone ->
        send(guest, {:relay_to_guest, data})
    end
  end

  defp idle?(%{role: :host, guests: guests} = state, now) when guests == %{} do
    timeout = state.config.room_idle_timeout_ms
    timeout > 0 and now - state.guestless_since >= timeout
  end

  defp idle?(_state, _now), do: false

  defp control(type, peer), do: ~s({"t":"#{type}","peer":#{peer}})

  defp schedule_tick(state) do
    Process.send_after(self(), :relay_tick, state.config.ping_interval_ms)
    state
  end

  defp seen(state), do: %{state | last_seen: now()}

  defp now, do: System.monotonic_time(:millisecond)

  # Room ids are secrets of a kind: logs show the first 4 characters only.
  defp tag(room), do: binary_part(room, 0, 4) <> "…"
end
