defmodule LowTelemetry.Handler do
  @moduledoc """
  The `:logger` handler. It runs inside whichever process is logging, so it
  does the least it can: encode the event and put the line in a table. Sending
  is `LowTelemetry.Buffer`'s job.

  It never raises (`:logger` removes a handler that does) and never blocks:
  when the buffer is full the event is counted as dropped and that is all.
  """

  alias LowTelemetry.{Buffer, Encoder, Queue}

  # Events logged by the sending machinery itself are not sent, or one failed
  # request could feed the next.
  @own_applications [:low_telemetry_client, :req, :finch, :mint, :nimble_pool]

  @type state :: %{
          config: LowTelemetry.Config.t(),
          formatter: Encoder.formatter(),
          queue: Queue.t()
        }

  @doc false
  @spec log(:logger.log_event(), %{config: state()}) :: :ok
  def log(%{meta: meta} = event, %{config: state}) do
    unless skip?(meta), do: store(event, state)
    :ok
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp skip?(%{low_telemetry_skip: true}), do: true
  defp skip?(%{application: application}) when application in @own_applications, do: true
  defp skip?(_meta), do: false

  defp store(event, %{queue: %Queue{table: table} = queue, config: config} = state) do
    case :ets.info(table, :size) do
      size when is_integer(size) and size < config.max_buffer ->
        line = Encoder.encode(event, config, state.formatter)
        # Unique and always growing, across processes: keeps lines in order.
        :ets.insert(table, {:erlang.unique_integer([:monotonic]), line})
        if size + 1 >= config.batch_size, do: wake(queue)

      # Full, or the table is gone because the queue itself is restarting.
      _full_or_gone ->
        :counters.add(queue.dropped, 1, 1)
    end
  end

  # Asks for an early flush, once: the flag is cleared when the flush starts.
  defp wake(%Queue{wake: wake}) do
    with :ok <- :atomics.compare_exchange(wake, 1, 0, 1),
         sender when is_pid(sender) <- Process.whereis(Buffer) do
      send(sender, :flush)
    end
  end
end
