defmodule PortalRelay.Router do
  @moduledoc """
  The relay's HTTP side.

    * `GET /r/<roomId>?role=host|guest` upgrades to a relay WebSocket
      (`PortalRelay.Socket`), after the per-IP and room-count checks.
    * `GET /healthz` answers `ok`.
    * `GET /stats` answers room and connection counts as JSON, only when
      `STATS_TOKEN` is set and sent as a bearer token.
    * `GET /.well-known/assetlinks.json` and
      `GET /.well-known/apple-app-site-association` serve the files their
      env vars name, or 404.
  """
  @behaviour Plug

  import Plug.Conn

  alias PortalRelay.Config
  alias PortalRelay.Limits

  @room_id ~r/\A[A-Za-z0-9_-]{10,64}\z/

  @impl Plug
  def init(%Config{} = config), do: config

  @impl Plug
  def call(%{method: method, path_info: ["r", room]} = conn, config) when method == "GET" do
    conn = fetch_query_params(conn)

    with {:ok, role} <- role(conn.query_params["role"]),
         true <- Regex.match?(@room_id, room) do
      upgrade(conn, room, role, config)
    else
      _bad -> text(conn, 404, "not found")
    end
  end

  def call(%{method: method, path_info: ["healthz"]} = conn, _config)
      when method in ["GET", "HEAD"],
      do: text(conn, 200, "ok")

  def call(%{method: "GET", path_info: ["stats"]} = conn, %{stats_token: token})
      when is_binary(token) do
    if bearer(conn) |> Plug.Crypto.secure_compare(token) do
      body =
        JSON.encode!(%{
          rooms: Registry.count(PortalRelay.Rooms),
          connections: Limits.connection_count()
        })

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, body)
    else
      conn
      |> put_resp_header("www-authenticate", "Bearer")
      |> text(401, "unauthorized")
    end
  end

  def call(%{method: "GET", path_info: [".well-known", "assetlinks.json"]} = conn, config),
    do: well_known(conn, config.assetlinks_file)

  def call(
        %{method: "GET", path_info: [".well-known", "apple-app-site-association"]} = conn,
        config
      ),
      do: well_known(conn, config.apple_app_site_association_file)

  def call(conn, _config), do: text(conn, 404, "not found")

  defp upgrade(conn, room, role, config) do
    ip = conn |> client_ip(config) |> Limits.key()

    cond do
      WebSockAdapter.UpgradeValidation.validate_upgrade(conn) != :ok ->
        text(conn, 426, "websocket upgrade required")

      Limits.take_upgrade_token(ip, config.upgrade_burst, config.upgrade_per_minute) != :ok ->
        conn |> put_resp_header("retry-after", "5") |> text(429, "too many connection attempts")

      role == :host and Registry.count(PortalRelay.Rooms) >= config.max_rooms ->
        conn |> put_resp_header("retry-after", "30") |> text(503, "relay full")

      Limits.track_connection(ip, config.max_conns_per_ip) != :ok ->
        conn |> put_resp_header("retry-after", "30") |> text(429, "too many connections")

      true ->
        conn
        |> WebSockAdapter.upgrade(PortalRelay.Socket, PortalRelay.Socket.open(room, role, config),
          max_frame_size: config.max_frame_bytes,
          # Bandit's own read timeout: a backstop behind the socket's silence check.
          timeout: config.silence_timeout_ms + config.ping_interval_ms,
          compress: false,
          validate_utf8: true
        )
        |> halt()
    end
  end

  defp role("host"), do: {:ok, :host}
  defp role("guest"), do: {:ok, :guest}
  defp role(_other), do: :error

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _rest] -> String.trim(token)
      _none -> ""
    end
  end

  defp well_known(conn, nil), do: text(conn, 404, "not found")

  defp well_known(conn, path) do
    if File.regular?(path) do
      conn
      |> put_resp_content_type("application/json", nil)
      |> send_file(200, path)
    else
      text(conn, 404, "not found")
    end
  end

  @doc """
  The client's IP.

    * `TRUST_PROXY=true`: `Fly-Client-IP`, else the last `X-Forwarded-For`
      entry, the one the proxy itself added. Entries before it come from the
      client and can be forged.
    * `TRUST_PROXY=cloudflared`: `Cf-Connecting-Ip`, but only on a connection
      from loopback, where a `cloudflared` tunnel on the same host connects
      from. Cloudflare's edge sets that header itself; other headers pass
      through from the client unchanged, so none of them are read.

  Without a usable header it is the socket's own peer address.
  """
  @spec client_ip(Plug.Conn.t(), Config.t()) :: :inet.ip_address()
  def client_ip(conn, %{trust_proxy: true}) do
    forwarded =
      case get_req_header(conn, "fly-client-ip") do
        [ip | _rest] ->
          ip

        [] ->
          conn
          |> get_req_header("x-forwarded-for")
          |> Enum.flat_map(&String.split(&1, ","))
          |> List.last()
      end

    parse_ip(forwarded, conn.remote_ip)
  end

  def client_ip(conn, %{trust_proxy: :cloudflared}) do
    if loopback?(conn.remote_ip) do
      conn |> get_req_header("cf-connecting-ip") |> List.first() |> parse_ip(conn.remote_ip)
    else
      conn.remote_ip
    end
  end

  def client_ip(conn, _config), do: conn.remote_ip

  defp parse_ip(text, fallback) when is_binary(text) do
    case :inet.parse_address(String.to_charlist(String.trim(text))) do
      {:ok, ip} -> ip
      {:error, _reason} -> fallback
    end
  end

  defp parse_ip(nil, fallback), do: fallback

  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # An IPv4-mapped IPv6 address, ::ffff:127.x.y.z.
  defp loopback?({0, 0, 0, 0, 0, 0xFFFF, high, _low}), do: div(high, 256) == 127
  defp loopback?(_ip), do: false

  defp text(conn, status, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
    |> halt()
  end
end
