defmodule LowTelemetry.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      case LowTelemetry.Config.load!(Application.get_all_env(:low_telemetry_client)) do
        :disabled ->
          []

        # Temporary: a client that keeps crashing is stopped, with a supervisor
        # report on the console, instead of taking the host app down with it.
        config ->
          [Supervisor.child_spec({LowTelemetry.Supervisor, config}, restart: :temporary)]
      end

    Supervisor.start_link(children, strategy: :one_for_one)
  end
end
