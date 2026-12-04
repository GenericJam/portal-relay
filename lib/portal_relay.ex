defmodule PortalRelay do
  @moduledoc """
  A relay for Portal's live sessions, speaking omp's Collab relay contract.

  Hosts open rooms, guests join them, and the relay passes sealed frames
  between them without reading them. `PortalRelay.Socket` holds the room
  logic, `PortalRelay.Router` the HTTP side, `PortalRelay.Config` the settings.
  """

  @doc "The Bandit options for a relay with `config`. `overrides` win (tests pass `port: 0`)."
  @spec bandit_options(PortalRelay.Config.t(), keyword()) :: keyword()
  def bandit_options(config, overrides \\ []) do
    Keyword.merge(
      [
        plug: {PortalRelay.Router, config},
        scheme: :http,
        ip: config.bind,
        port: config.port,
        http_options: [log_protocol_errors: false],
        websocket_options: [max_frame_size: config.max_frame_bytes]
      ],
      overrides
    )
  end
end
