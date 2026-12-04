defmodule PortalRelay.RelayTest do
  # Real WebSocket clients against a relay on a random port. The rooms
  # registry and the per-IP tables are shared, so the tests run one at a time.
  use ExUnit.Case, async: false

  alias PortalRelay.Client
  alias PortalRelay.Config

  @moduletag :capture_log

  defp start_relay(settings \\ []) do
    # Every test connects from 127.0.0.1: only the limit tests, which use
    # made-up IPs of their own, should ever meet a per-IP limit.
    defaults = %Config{
      ping_interval_ms: 1_000,
      silence_timeout_ms: 5_000,
      upgrade_burst: 100_000,
      max_conns_per_ip: 100_000
    }

    config = struct(defaults, settings)

    options =
      PortalRelay.bandit_options(config, ip: :loopback, port: 0, startup_log: false)

    server = start_supervised!({Bandit, options})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "ws://127.0.0.1:#{port}"
  end

  defp new_room, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp url(base, room, role), do: "#{base}/r/#{room}?role=#{role}"

  defp open(base, room, role, opts \\ []) do
    {:ok, client} = Client.connect(url(base, room, role), opts)
    client
  end

  # A host with its room open, and a guest in it as peer 1.
  defp room_with_guest(base) do
    room = new_room()
    host = open(base, room, :host)
    guest = open(base, room, :guest)
    assert_text(host, %{"t" => "peer-joined", "peer" => 1})
    {room, host, guest}
  end

  defp assert_text(client, expected) do
    assert_receive {Client, ^client, {:text, json}}, 2_000
    assert JSON.decode!(json) == expected
  end

  defp assert_binary(client, expected) do
    assert_receive {Client, ^client, {:binary, ^expected}}, 2_000
  end

  defp assert_closed(client, code, timeout \\ 2_000) do
    assert_receive {Client, ^client, {:closed, ^code}}, timeout
  end

  defp http_get(base, path, headers \\ []) do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    url = String.replace_prefix(base, "ws://", "http://") <> path
    headers = Enum.map(headers, fn {name, value} -> {~c"#{name}", ~c"#{value}"} end)

    {:ok, {{_version, status, _reason}, _headers, body}} =
      :httpc.request(:get, {~c"#{url}", headers}, [], body_format: :binary)

    {status, body}
  end

  # Upgrades from a made-up client IP: the per-IP tests stay apart from the rest.
  defp from_ip(ip), do: [headers: [{"x-forwarded-for", ip}]]

  defp await(check, tries \\ 50) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && await(check, tries - 1)
    end
  end

  describe "rooms" do
    test "a host creates the room, and guests join it" do
      base = start_relay()
      room = new_room()
      host = open(base, room, :host)
      assert [{_pid, nil}] = Registry.lookup(PortalRelay.Rooms, room)

      _guest = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 1})
    end

    test "a second host for a live room gets 4009, and the room stays" do
      base = start_relay()
      room = new_room()
      host = open(base, room, :host)

      second = open(base, room, :host)
      assert_closed(second, 4009)

      _guest = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 1})
    end

    test "a guest to a missing room gets 4004" do
      base = start_relay()
      guest = open(base, new_room(), :guest)
      assert_closed(guest, 4004)
    end

    test "a full room refuses the next guest with 4029" do
      base = start_relay(max_guests: 2)
      room = new_room()
      host = open(base, room, :host)

      for peer <- 1..2 do
        open(base, room, :guest)
        assert_text(host, %{"t" => "peer-joined", "peer" => peer})
      end

      third = open(base, room, :guest)
      assert_closed(third, 4029)
      refute_receive {Client, ^host, {:text, _json}}, 200
    end

    test "peers join and leave, and peer ids are never reused" do
      base = start_relay()
      {room, host, first} = room_with_guest(base)
      _second = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 2})

      Client.close(first)
      assert_text(host, %{"t" => "peer-left", "peer" => 1})

      _third = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 3})
    end

    test "a guest frame reaches the host with the guest's peer id in its envelope" do
      base = start_relay()
      {room, host, _first} = room_with_guest(base)
      second = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 2})

      Client.send_binary(second, <<0::32, "sealed">>)
      assert_binary(host, <<2::32, "sealed">>)

      Client.send_binary(second, <<77::32, "forged">>)
      assert_binary(host, <<2::32, "forged">>)
    end

    test "peer 0 broadcasts to every guest, peer N reaches guest N only" do
      base = start_relay()
      {room, host, first} = room_with_guest(base)
      second = open(base, room, :guest)
      assert_text(host, %{"t" => "peer-joined", "peer" => 2})

      Client.send_binary(host, <<0::32, "everyone">>)
      assert_binary(first, <<0::32, "everyone">>)
      assert_binary(second, <<0::32, "everyone">>)

      Client.send_binary(host, <<2::32, "second">>)
      assert_binary(second, <<2::32, "second">>)
      refute_receive {Client, ^first, {:binary, _data}}, 200

      Client.send_binary(host, <<9::32, "nobody">>)
      refute_receive {Client, _client, {:binary, _data}}, 200
    end

    test "a host that leaves closes the room: room-closed, then 4001" do
      base = start_relay()
      {room, host, guest} = room_with_guest(base)

      Client.close(host)
      assert_text(guest, %{"t" => "room-closed"})
      assert_closed(guest, 4001)

      _new_host = open(base, room, :host)
      assert [{_pid, nil}] = Registry.lookup(PortalRelay.Rooms, room)
    end

    test "a room no guest joined for the idle timeout is closed" do
      base =
        start_relay(ping_interval_ms: 50, silence_timeout_ms: 1_000, room_idle_timeout_ms: 200)

      room = new_room()
      host = open(base, room, :host)

      assert_closed(host, 1001)
      assert Registry.lookup(PortalRelay.Rooms, room) == []
    end
  end

  describe "frames" do
    test "a frame over the limit closes the socket with 1009" do
      base = start_relay(max_frame_bytes: 4096)
      {_room, host, guest} = room_with_guest(base)

      Client.send_binary(guest, <<0::32, :binary.copy("x", 5_000)::binary>>)
      assert_closed(guest, 1009)
      assert_text(host, %{"t" => "peer-left", "peer" => 1})
    end

    test "a 600 KB frame passes under the default limit" do
      base = start_relay(max_frame_bytes: %Config{}.max_frame_bytes)
      {_room, host, guest} = room_with_guest(base)
      data = <<0::32, :crypto.strong_rand_bytes(600 * 1024)::binary>>

      Client.send_binary(host, data)
      assert_binary(guest, data)
    end
  end

  describe "liveness" do
    test "a silent host is retired, its guests are told, and a new host can claim the room" do
      base = start_relay(ping_interval_ms: 100, silence_timeout_ms: 300)
      room = new_room()
      silent = open(base, room, :host, answer_pings: false)
      # Out of step with the host's ticks: a ping that lands together with the
      # close makes WebSockex fail its pong on the half-closed socket and drop
      # the frames still buffered (a client quirk, not the relay's).
      Process.sleep(50)
      guest = open(base, room, :guest)

      reclaim = open(base, room, :host)
      assert_closed(reclaim, 4009)

      assert_text(guest, %{"t" => "room-closed"})
      assert_closed(guest, 4001)
      assert_closed(silent, 1001)

      _host = open(base, room, :host)
      assert [{_pid, nil}] = Registry.lookup(PortalRelay.Rooms, room)
    end

    test "a host that answers pings stays" do
      base = start_relay(ping_interval_ms: 50, silence_timeout_ms: 150)
      room = new_room()
      host = open(base, room, :host)

      refute_receive {Client, ^host, {:closed, _code}}, 500
      assert [{_pid, nil}] = Registry.lookup(PortalRelay.Rooms, room)
    end
  end

  describe "limits" do
    test "one IP may hold max_conns_per_ip sockets, others are unaffected" do
      base = start_relay(trust_proxy: true, max_conns_per_ip: 2)
      room = new_room()
      host = open(base, room, :host, from_ip("10.0.0.1"))
      _guest = open(base, room, :guest, from_ip("10.0.0.1"))

      assert {:error, %WebSockex.RequestError{code: 429}} =
               Client.connect(url(base, room, :guest), from_ip("10.0.0.1"))

      _other = open(base, room, :guest, from_ip("10.0.0.2"))
      assert_text(host, %{"t" => "peer-joined", "peer" => 1})
      assert_text(host, %{"t" => "peer-joined", "peer" => 2})

      Client.close(host)

      await(fn ->
        match?({:ok, _client}, Client.connect(url(base, new_room(), :host), from_ip("10.0.0.1")))
      end)
    end

    test "upgrades from one IP are rate limited" do
      base = start_relay(trust_proxy: true, upgrade_burst: 2, upgrade_per_minute: 1)

      for _try <- 1..2 do
        assert {:ok, _client} = Client.connect(url(base, new_room(), :host), from_ip("10.0.1.1"))
      end

      assert {:error, %WebSockex.RequestError{code: 429}} =
               Client.connect(url(base, new_room(), :host), from_ip("10.0.1.1"))

      assert {:ok, _client} = Client.connect(url(base, new_room(), :host), from_ip("10.0.1.2"))
    end

    test "an IPv6 /64 counts as one client" do
      base = start_relay(trust_proxy: true, upgrade_burst: 2, upgrade_per_minute: 1)

      for host_part <- ["1", "2"] do
        assert {:ok, _client} =
                 Client.connect(
                   url(base, new_room(), :host),
                   from_ip("2001:db8:1:1::" <> host_part)
                 )
      end

      assert {:error, %WebSockex.RequestError{code: 429}} =
               Client.connect(url(base, new_room(), :host), from_ip("2001:db8:1:1::3"))

      assert {:ok, _client} =
               Client.connect(url(base, new_room(), :host), from_ip("2001:db8:1:2::1"))
    end

    test "the limits key keeps IPv4 and IPv4-mapped addresses whole" do
      assert PortalRelay.Limits.key({203, 0, 113, 9}) == {203, 0, 113, 9}
      mapped = {0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7109}
      assert PortalRelay.Limits.key(mapped) == mapped

      assert PortalRelay.Limits.key({0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}) ==
               {0x2001, 0xDB8, 1, 2, 0, 0, 0, 0}
    end

    test "past max_rooms a new host gets 503" do
      await(fn -> Registry.count(PortalRelay.Rooms) == 0 end, 100)
      base = start_relay(max_rooms: 1)
      _host = open(base, new_room(), :host)

      assert {:error, %WebSockex.RequestError{code: 503}} =
               Client.connect(url(base, new_room(), :host))
    end
  end

  describe "http" do
    test "healthz answers ok" do
      assert http_get(start_relay(), "/healthz") == {200, "ok"}
    end

    test "a room path that isn't a WebSocket upgrade gets 426, a bad one 404" do
      base = start_relay()
      assert {426, _body} = http_get(base, "/r/#{new_room()}?role=host")
      assert {404, _body} = http_get(base, "/r/short?role=host")
      assert {404, _body} = http_get(base, "/r/#{new_room()}?role=owner")
      assert {404, _body} = http_get(base, "/elsewhere")
    end

    test "stats need the configured bearer token" do
      assert {404, _body} = http_get(start_relay(), "/stats")

      base = start_relay(stats_token: "s3cret")
      _host = open(base, new_room(), :host)
      assert {401, _body} = http_get(base, "/stats")
      assert {401, _body} = http_get(base, "/stats", [{"authorization", "Bearer nope"}])

      assert {200, body} = http_get(base, "/stats", [{"authorization", "Bearer s3cret"}])
      assert %{"rooms" => rooms, "connections" => connections} = JSON.decode!(body)
      assert rooms >= 1 and connections >= 1
    end

    @tag :tmp_dir
    test "the well-known files are served when configured", %{tmp_dir: dir} do
      assert {404, _body} = http_get(start_relay(), "/.well-known/assetlinks.json")

      assetlinks = Path.join(dir, "assetlinks.json")
      File.write!(assetlinks, ~s([{"relation":[]}]))
      aasa = Path.join(dir, "aasa.json")
      File.write!(aasa, ~s({"applinks":{}}))

      base = start_relay(assetlinks_file: assetlinks, apple_app_site_association_file: aasa)
      assert http_get(base, "/.well-known/assetlinks.json") == {200, ~s([{"relation":[]}])}

      assert http_get(base, "/.well-known/apple-app-site-association") ==
               {200, ~s({"applinks":{}})}

      missing = start_relay(assetlinks_file: Path.join(dir, "missing.json"))
      assert {404, _body} = http_get(missing, "/.well-known/assetlinks.json")
    end
  end

  describe "client_ip/2" do
    defp conn(headers) do
      Enum.reduce(headers, Plug.Test.conn(:get, "/"), fn {name, value}, conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)
    end

    test "ignores forwarding headers unless the proxy is trusted" do
      conn = conn([{"x-forwarded-for", "203.0.113.9"}, {"fly-client-ip", "203.0.113.8"}])
      assert PortalRelay.Router.client_ip(conn, %Config{}) == {127, 0, 0, 1}
    end

    test "behind a trusted proxy prefers Fly-Client-IP, then the last X-Forwarded-For entry" do
      trusted = %Config{trust_proxy: true}

      assert PortalRelay.Router.client_ip(
               conn([{"x-forwarded-for", "1.1.1.1"}, {"fly-client-ip", "2001:db8::1"}]),
               trusted
             ) == {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}

      assert PortalRelay.Router.client_ip(
               conn([{"x-forwarded-for", "6.6.6.6, 203.0.113.9"}]),
               trusted
             ) == {203, 0, 113, 9}

      assert PortalRelay.Router.client_ip(conn([{"x-forwarded-for", "junk"}]), trusted) ==
               {127, 0, 0, 1}
    end

    test "behind cloudflared reads only Cf-Connecting-Ip, and only from loopback" do
      tunnel = %Config{trust_proxy: :cloudflared}

      assert PortalRelay.Router.client_ip(
               conn([{"cf-connecting-ip", "203.0.113.9"}, {"fly-client-ip", "6.6.6.6"}]),
               tunnel
             ) == {203, 0, 113, 9}

      # Headers a client can send through Cloudflare unchanged are ignored.
      assert PortalRelay.Router.client_ip(
               conn([{"fly-client-ip", "6.6.6.6"}, {"x-forwarded-for", "6.6.6.7"}]),
               tunnel
             ) == {127, 0, 0, 1}

      ipv6_loopback = %{
        conn([{"cf-connecting-ip", "2001:db8::1"}])
        | remote_ip: {0, 0, 0, 0, 0, 0, 0, 1}
      }

      assert PortalRelay.Router.client_ip(ipv6_loopback, tunnel) ==
               {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}

      # Not from loopback: whoever connected sent the header, so it isn't trusted.
      direct = %{conn([{"cf-connecting-ip", "203.0.113.9"}]) | remote_ip: {198, 51, 100, 7}}
      assert PortalRelay.Router.client_ip(direct, tunnel) == {198, 51, 100, 7}

      mapped = %{
        conn([{"cf-connecting-ip", "203.0.113.9"}])
        | remote_ip: {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6407}
      }

      assert PortalRelay.Router.client_ip(mapped, tunnel) ==
               {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6407}

      mapped_loopback = %{
        conn([{"cf-connecting-ip", "203.0.113.9"}])
        | remote_ip: {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001}
      }

      assert PortalRelay.Router.client_ip(mapped_loopback, tunnel) == {203, 0, 113, 9}

      # A header that isn't one address counts as the tunnel's own.
      for junk <- ["junk", "203.0.113.9, 6.6.6.6"] do
        assert PortalRelay.Router.client_ip(conn([{"cf-connecting-ip", junk}]), tunnel) ==
                 {127, 0, 0, 1}
      end
    end
  end
end
