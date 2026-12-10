import Config

if config_env() == :test do
  # The collector is started by the tests, with a throwaway config.
  config :collector, autostart: false
  config :logger, level: :debug
  config :logger, :default_handler, level: :critical
end
