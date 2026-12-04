defmodule PortalRelay.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        {Registry,
         keys: :unique, name: PortalRelay.Rooms, partitions: System.schedulers_online()},
        PortalRelay.Limits
      ] ++ server()

    Supervisor.start_link(children, strategy: :rest_for_one, name: PortalRelay.Supervisor)
  end

  # The tests start their own servers, each with its own settings.
  defp server do
    if Application.get_env(:portal_relay, :server, true) do
      [{Bandit, PortalRelay.bandit_options(PortalRelay.Config.from_env(System.get_env()))}]
    else
      []
    end
  end
end
