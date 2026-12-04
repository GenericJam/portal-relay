defmodule PortalRelay.Client do
  @moduledoc """
  A bare relay client for `mix relay.smoke` and the tests. Not part of the
  release: WebSockex stays out of it.

  It reports to its owner as `{PortalRelay.Client, pid, event}`, where event is
  `{:text, json}`, `{:binary, bytes}` or `{:closed, code}` (`code` is `nil`
  when the connection dropped without a close frame).
  """
  use WebSockex

  @doc """
  Connects to `url` (`ws://` or `wss://`). Options: `:headers` (extra request
  headers) and `answer_pings: false`, which keeps the client silent to play a
  host whose network went away.
  """
  @spec connect(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def connect(url, opts \\ []) do
    uri = URI.parse(url)
    state = %{owner: self(), answer_pings: Keyword.get(opts, :answer_pings, true)}
    conn_opts = [extra_headers: Keyword.get(opts, :headers, [])] ++ tls(uri)
    WebSockex.start(url, __MODULE__, state, conn_opts ++ [socket_connect_timeout: 10_000])
  end

  @doc "Sends a binary frame."
  def send_binary(client, data), do: WebSockex.send_frame(client, {:binary, data})

  @doc "Closes the connection with a normal close frame."
  def close(client), do: WebSockex.cast(client, :close)

  defp tls(%URI{scheme: "wss", host: host}) do
    [
      insecure: false,
      ssl_options: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        server_name_indication: String.to_charlist(host),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp tls(_uri), do: []

  @impl WebSockex
  def handle_frame({type, data}, state) when type in [:text, :binary] do
    send(state.owner, {__MODULE__, self(), {type, data}})
    {:ok, state}
  end

  @impl WebSockex
  def handle_ping(_ping, %{answer_pings: false} = state), do: {:ok, state}
  def handle_ping({:ping, payload}, state), do: {:reply, {:pong, payload}, state}
  def handle_ping(:ping, state), do: {:reply, :pong, state}

  @impl WebSockex
  def handle_cast(:close, state), do: {:close, state}

  @impl WebSockex
  def handle_disconnect(%{reason: reason}, state) do
    code =
      case reason do
        {_side, code, _message} when is_integer(code) -> code
        {_side, :normal} -> 1000
        _dropped -> nil
      end

    send(state.owner, {__MODULE__, self(), {:closed, code}})
    {:ok, state}
  end
end
