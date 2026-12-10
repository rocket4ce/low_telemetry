defmodule LowTelemetry.Queue do
  @moduledoc """
  Owns what the handler writes and the sender reads: the table of lines, the
  count of dropped events and the wake flag. It installs the `:logger` handler
  when it starts and removes it when the app shuts down.

  It does nothing else, so it has no reason to crash. A crash of the sender
  therefore loses no line and never touches the handler, which matters:
  `:logger` does not remove and add handlers atomically, and doing both while
  another process changes handlers can leave the same handler listed twice.
  """

  use GenServer

  alias LowTelemetry.{Config, Encoder, Handler}

  @handler_id :low_telemetry

  @enforce_keys [:table, :dropped, :wake]
  defstruct [:table, :dropped, :wake]

  @type t :: %__MODULE__{
          table: :ets.table(),
          dropped: :counters.counters_ref(),
          wake: :atomics.atomics_ref()
        }

  def start_link(%Config{} = config),
    do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "The id the handler is installed under."
  @spec handler_id() :: :low_telemetry
  def handler_id, do: @handler_id

  @doc "The table and counters, for the sender."
  @spec get() :: t()
  def get, do: GenServer.call(__MODULE__, :get)

  @impl true
  def init(%Config{} = config) do
    Process.flag(:trap_exit, true)

    queue = %__MODULE__{
      table: :ets.new(__MODULE__, [:ordered_set, :public, write_concurrency: true]),
      dropped: :counters.new(1, [:write_concurrency]),
      wake: :atomics.new(1, [])
    }

    case install(%{config: config, formatter: Encoder.formatter(config), queue: queue}) do
      :ok -> {:ok, queue}
      {:error, _reason} -> {:stop, :handler_not_installed}
    end
  end

  @impl true
  def handle_call(:get, _from, queue), do: {:reply, queue, queue}

  @impl true
  def handle_info(_message, queue), do: {:noreply, queue}

  @impl true
  def terminate(_reason, _queue) do
    :logger.remove_handler(@handler_id)
    :ok
  end

  defp install(handler_state) do
    case :logger.add_handler(@handler_id, Handler, %{level: :all, config: handler_state}) do
      :ok ->
        :ok

      # Left behind by an incarnation that was killed: it is pointed at the new
      # table in place, never removed and added again.
      {:error, {:already_exist, @handler_id}} ->
        :logger.update_handler_config(@handler_id, :config, handler_state)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
