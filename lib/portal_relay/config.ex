defmodule PortalRelay.Config do
  @moduledoc """
  The relay's settings. Each one comes from an environment variable and has a
  default, so a bare start works. `from_env/1` reads them once at boot and
  refuses a value it can't use, so a typo stops the relay instead of running it
  with a surprise.

  | Variable | Default | Meaning |
  | --- | --- | --- |
  | `PORT` | 4000 | TCP port to listen on |
  | `BIND_ADDRESS` | 0.0.0.0 | Address to listen on (`127.0.0.1` behind a local proxy) |
  | `MAX_FRAME_BYTES` | 2097152 | Largest WebSocket frame or message accepted |
  | `MAX_GUESTS_PER_ROOM` | 32 | Guests one room holds before it refuses with 4029 |
  | `MAX_ROOMS` | 2000 | Rooms open at once; a new host past it gets HTTP 503 |
  | `MAX_CONNECTIONS_PER_IP` | 64 | Open WebSockets from one client IP |
  | `UPGRADE_BURST` | 60 | WebSocket upgrades one IP may make in a burst |
  | `UPGRADE_RATE_PER_MINUTE` | 120 | How fast that burst refills |
  | `PING_INTERVAL_SECONDS` | 10 | How often the relay pings each socket |
  | `SILENCE_TIMEOUT_SECONDS` | 30 | A socket silent this long (no pong either) is dropped |
  | `ROOM_IDLE_TIMEOUT_SECONDS` | 86400 | A room with no guest for this long is closed (0: never) |
  | `TRUST_PROXY` | false | `true`: client IP from `Fly-Client-IP` / `X-Forwarded-For`; `cloudflared`: from `Cf-Connecting-Ip` on loopback connections |
  | `STATS_TOKEN` | unset | Enables `GET /stats` for this bearer token |
  | `ASSETLINKS_FILE` | unset | File served at `/.well-known/assetlinks.json` |
  | `APPLE_APP_SITE_ASSOCIATION_FILE` | unset | File served at `/.well-known/apple-app-site-association` |
  """

  defstruct port: 4000,
            bind: {0, 0, 0, 0},
            max_frame_bytes: 2 * 1024 * 1024,
            max_guests: 32,
            max_rooms: 2000,
            max_conns_per_ip: 64,
            upgrade_burst: 60,
            upgrade_per_minute: 120,
            ping_interval_ms: 10_000,
            silence_timeout_ms: 30_000,
            room_idle_timeout_ms: 86_400_000,
            trust_proxy: false,
            stats_token: nil,
            assetlinks_file: nil,
            apple_app_site_association_file: nil

  @type t :: %__MODULE__{
          port: :inet.port_number(),
          bind: :inet.ip_address(),
          max_frame_bytes: pos_integer(),
          max_guests: pos_integer(),
          max_rooms: pos_integer(),
          max_conns_per_ip: pos_integer(),
          upgrade_burst: pos_integer(),
          upgrade_per_minute: pos_integer(),
          ping_interval_ms: pos_integer(),
          silence_timeout_ms: pos_integer(),
          room_idle_timeout_ms: non_neg_integer(),
          trust_proxy: boolean() | :cloudflared,
          stats_token: String.t() | nil,
          assetlinks_file: Path.t() | nil,
          apple_app_site_association_file: Path.t() | nil
        }

  @doc "Reads the settings from `env` (a map like `System.get_env/0`). Raises on a bad value."
  @spec from_env(%{optional(String.t()) => String.t()}) :: t()
  def from_env(env) do
    config = %__MODULE__{
      port: integer(env, "PORT", 4000, 0..65_535),
      bind: address(env, "BIND_ADDRESS", {0, 0, 0, 0}),
      max_frame_bytes:
        integer(env, "MAX_FRAME_BYTES", 2 * 1024 * 1024, 1024..(256 * 1024 * 1024)),
      max_guests: integer(env, "MAX_GUESTS_PER_ROOM", 32, 1..100_000),
      max_rooms: integer(env, "MAX_ROOMS", 2000, 1..10_000_000),
      max_conns_per_ip: integer(env, "MAX_CONNECTIONS_PER_IP", 64, 1..10_000_000),
      upgrade_burst: integer(env, "UPGRADE_BURST", 60, 1..10_000_000),
      upgrade_per_minute: integer(env, "UPGRADE_RATE_PER_MINUTE", 120, 1..10_000_000),
      ping_interval_ms: integer(env, "PING_INTERVAL_SECONDS", 10, 1..3600) * 1000,
      silence_timeout_ms: integer(env, "SILENCE_TIMEOUT_SECONDS", 30, 2..86_400) * 1000,
      room_idle_timeout_ms:
        integer(env, "ROOM_IDLE_TIMEOUT_SECONDS", 86_400, 0..31_536_000) * 1000,
      trust_proxy: trust_proxy(env, "TRUST_PROXY"),
      stats_token: optional(env, "STATS_TOKEN"),
      assetlinks_file: optional(env, "ASSETLINKS_FILE"),
      apple_app_site_association_file: optional(env, "APPLE_APP_SITE_ASSOCIATION_FILE")
    }

    if config.silence_timeout_ms <= config.ping_interval_ms do
      raise ArgumentError,
            "SILENCE_TIMEOUT_SECONDS must be longer than PING_INTERVAL_SECONDS, " <>
              "or every socket is dropped before its pong can arrive"
    end

    config
  end

  defp integer(env, name, default, range) do
    case env[name] do
      nil ->
        default

      text ->
        case Integer.parse(String.trim(text)) do
          {value, ""} when value >= range.first and value <= range.last ->
            value

          _other ->
            raise ArgumentError,
                  "#{name} must be a whole number from #{range.first} to #{range.last}, got #{inspect(text)}"
        end
    end
  end

  defp address(env, name, default) do
    case env[name] do
      nil ->
        default

      text ->
        case :inet.parse_address(String.to_charlist(String.trim(text))) do
          {:ok, ip} ->
            ip

          {:error, _} ->
            raise ArgumentError, "#{name} must be an IP address, got #{inspect(text)}"
        end
    end
  end

  defp trust_proxy(env, name) do
    case env[name] && String.downcase(String.trim(env[name])) do
      nil ->
        false

      value when value in ["true", "1", "yes"] ->
        true

      value when value in ["false", "0", "no", ""] ->
        false

      "cloudflared" ->
        :cloudflared

      _other ->
        raise ArgumentError,
              "#{name} must be true, false or cloudflared, got #{inspect(env[name])}"
    end
  end

  defp optional(env, name) do
    case env[name] && String.trim(env[name]) do
      nil -> nil
      "" -> nil
      value -> value
    end
  end
end
