defmodule PortalRelay.MixProject do
  use Mix.Project

  def project do
    [
      app: :portal_relay,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [portal_relay: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {PortalRelay.Application, []}
    ]
  end

  def cli do
    [preferred_envs: [credo: :test]]
  end

  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:websock_adapter, "~> 0.5"},
      # The WebSocket client of `mix relay.smoke` and the tests. Not part of the release.
      {:websockex, "~> 0.5.1", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
