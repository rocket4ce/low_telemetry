import Config

# Tests start their own instance with a throwaway config.
config :collector, autostart: false

config :logger, level: :warning
