defmodule Mix.Tasks.Relay.Smoke do
  @shortdoc "Checks a running relay end to end"
  @moduledoc """
  Checks a running relay end to end:

      mix relay.smoke wss://relay.example.com
      mix relay.smoke ws://127.0.0.1:4000

  It picks a random room and checks, in order: a guest to the missing room
  gets 4004, a host opens it, a second host gets 4009, a guest joins
  (peer-joined), a guest frame reaches the host with the guest's peer id,
  host broadcast and targeted frames reach the guest, the guest leaves
  (peer-left), and a host that leaves closes the room (room-closed, 4001).
  It exits non-zero at the first failure.
  """
  use Mix.Task

  alias PortalRelay.Client

  @wait 5_000

  @impl Mix.Task
  def run([base]) do
    {:ok, _apps} = Application.ensure_all_started([:ssl, :websockex])
    base = String.trim_trailing(base, "/")
    room = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    host_url = "#{base}/r/#{room}?role=host"
    guest_url = "#{base}/r/#{room}?role=guest"

    step("a guest to a missing room gets 4004", fn ->
      guest = open!(guest_url)
      expect_close(guest, 4004)
    end)

    host = step("a host opens the room", fn -> open!(host_url) end)

    step("a second host gets 4009", fn -> open!(host_url) |> expect_close(4009) end)

    {guest, peer} =
      step("a guest joins (peer-joined)", fn ->
        guest = open!(guest_url)
        %{"t" => "peer-joined", "peer" => peer} = expect_text(host)
        {guest, peer}
      end)

    step("a guest frame reaches the host as peer #{peer}", fn ->
      Client.send_binary(guest, <<0::32, "from the guest">>)
      ^peer = peer_of(expect_binary(host, <<"from the guest">>))
    end)

    step("a host broadcast reaches the guest", fn ->
      Client.send_binary(host, <<0::32, "to everyone">>)
      expect_binary(guest, <<"to everyone">>)
    end)

    step("a targeted host frame reaches the guest", fn ->
      Client.send_binary(host, <<peer::32, "to you">>)
      expect_binary(guest, <<"to you">>)
    end)

    step("a guest that leaves is reported (peer-left)", fn ->
      Client.close(guest)
      %{"t" => "peer-left", "peer" => ^peer} = expect_text(host)
    end)

    step("a host that leaves closes the room (room-closed, 4001)", fn ->
      guest = open!(guest_url)
      %{"t" => "peer-joined"} = expect_text(host)
      Client.close(host)
      %{"t" => "room-closed"} = expect_text(guest)
      expect_close(guest, 4001)
    end)

    Mix.shell().info("The relay at #{base} passed.")
  end

  def run(_args), do: Mix.raise("Usage: mix relay.smoke wss://relay.example.com")

  defp step(name, check) do
    result = check.()
    Mix.shell().info("ok   #{name}")
    result
  rescue
    error in [MatchError, RuntimeError] ->
      Mix.raise("FAIL #{name}: #{Exception.message(error)}")
  end

  defp open!(url) do
    case Client.connect(url) do
      {:ok, client} -> client
      {:error, reason} -> raise "couldn't connect: #{inspect(reason)}"
    end
  end

  defp expect_text(client) do
    receive do
      {Client, ^client, {:text, json}} -> JSON.decode!(json)
      {Client, ^client, {:closed, code}} -> raise "closed with #{inspect(code)}"
    after
      @wait -> raise "no message in #{@wait} ms"
    end
  end

  defp expect_binary(client, payload) do
    receive do
      {Client, ^client, {:binary, <<_peer::32, ^payload::binary>> = data}} -> data
      {Client, ^client, {:closed, code}} -> raise "closed with #{inspect(code)}"
    after
      @wait -> raise "no frame in #{@wait} ms"
    end
  end

  defp expect_close(client, code) do
    receive do
      {Client, ^client, {:closed, ^code}} -> :ok
      {Client, ^client, {:closed, other}} -> raise "closed with #{inspect(other)}, not #{code}"
    after
      @wait -> raise "no close in #{@wait} ms"
    end
  end

  defp peer_of(<<peer::32, _payload::binary>>), do: peer
end
