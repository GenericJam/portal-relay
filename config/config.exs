import Config

# The tests start their own relays on random ports.
config :portal_relay, server: config_env() != :test

config :logger, level: if(config_env() == :prod, do: :info, else: :debug)

if config_env() == :test, do: config(:logger, level: :warning)
