defmodule LowTelemetry.Supervisor do
  @moduledoc """
  The client's processes: the queue the handler writes to, then the sender.
  """

  use Supervisor

  alias LowTelemetry.{Buffer, Config, Queue}

  # Not registered under a name: its children are, and that is what keeps a
  # second client from starting.
  @spec start_link(Config.t()) :: Supervisor.on_start()
  def start_link(%Config{} = config), do: Supervisor.start_link(__MODULE__, config)

  # The sender holds the queue's table: if the queue ever restarts, so does it.
  @impl true
  def init(%Config{} = config),
    do: Supervisor.init([{Queue, config}, {Buffer, config}], strategy: :rest_for_one)
end
