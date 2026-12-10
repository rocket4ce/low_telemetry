import Config

# The collector's own output is plain text on stdout, so it only ever carries
# the message: no metadata, which could hold request data.
config :logger, :default_formatter, format: "$time [$level] $message\n", metadata: []

config :logger, handle_sasl_reports: false

import_config "#{config_env()}.exs"
