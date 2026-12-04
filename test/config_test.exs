defmodule PortalRelay.ConfigTest do
  use ExUnit.Case, async: true

  alias PortalRelay.Config

  test "an empty environment gives the defaults" do
    assert Config.from_env(%{}) == %Config{}
  end

  test "reads every variable" do
    config =
      Config.from_env(%{
        "PORT" => "8080",
        "BIND_ADDRESS" => "::",
        "MAX_FRAME_BYTES" => "1048576",
        "MAX_GUESTS_PER_ROOM" => "8",
        "MAX_ROOMS" => "50",
        "MAX_CONNECTIONS_PER_IP" => "16",
        "UPGRADE_BURST" => "10",
        "UPGRADE_RATE_PER_MINUTE" => "30",
        "PING_INTERVAL_SECONDS" => "5",
        "SILENCE_TIMEOUT_SECONDS" => "20",
        "ROOM_IDLE_TIMEOUT_SECONDS" => "0",
        "TRUST_PROXY" => "true",
        "STATS_TOKEN" => "t",
        "ASSETLINKS_FILE" => "/a.json",
        "APPLE_APP_SITE_ASSOCIATION_FILE" => " "
      })

    assert config == %Config{
             port: 8080,
             bind: {0, 0, 0, 0, 0, 0, 0, 0},
             max_frame_bytes: 1_048_576,
             max_guests: 8,
             max_rooms: 50,
             max_conns_per_ip: 16,
             upgrade_burst: 10,
             upgrade_per_minute: 30,
             ping_interval_ms: 5_000,
             silence_timeout_ms: 20_000,
             room_idle_timeout_ms: 0,
             trust_proxy: true,
             stats_token: "t",
             assetlinks_file: "/a.json",
             apple_app_site_association_file: nil
           }
  end

  test "refuses values it can't use" do
    for env <- [
          %{"PORT" => "http"},
          %{"MAX_GUESTS_PER_ROOM" => "0"},
          %{"BIND_ADDRESS" => "localhost"},
          %{"TRUST_PROXY" => "maybe"},
          %{"PING_INTERVAL_SECONDS" => "30", "SILENCE_TIMEOUT_SECONDS" => "30"}
        ] do
      assert_raise ArgumentError, fn -> Config.from_env(env) end
    end
  end

  test "TRUST_PROXY=cloudflared selects the tunnel mode" do
    assert Config.from_env(%{"TRUST_PROXY" => "Cloudflared"}).trust_proxy == :cloudflared
  end
end
