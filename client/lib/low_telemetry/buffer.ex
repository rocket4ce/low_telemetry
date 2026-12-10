defmodule LowTelemetry.Buffer do
  @moduledoc """
  Owns the buffered lines and sends them to the collector in batches: every
  second, or as soon as a batch is full.

  A batch leaves the buffer only when the collector has answered for it. While
  the collector cannot be reached the lines wait, up to `max_buffer`; past that
  new events are dropped and counted, and the count is sent as a log line of
  its own once the collector is back. The app is never slowed down.
  """

  use GenServer

  alias LowTelemetry.{Config, Encoder, Queue}

  require Logger

  @max_backoff_ms 30_000
  @shutdown_flush_ms 3_000

  def start_link(%Config{} = config),
    do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Sends everything buffered now and waits for the answer. For tests and shutdown hooks."
  @spec flush(timeout()) :: :ok | {:error, term()}
  def flush(timeout \\ 15_000), do: GenServer.call(__MODULE__, :flush, timeout)

  @doc "Lines waiting to be sent and events dropped since the last report."
  @spec stats() :: %{buffered: non_neg_integer(), dropped: non_neg_integer()}
  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl true
  def init(%Config{} = config) do
    Process.flag(:trap_exit, true)
    # What this process logs (HTTP failures) stays on the console.
    Logger.metadata(low_telemetry_skip: true)

    # The lines live in the queue, so the ones a crashed sender left are still there.
    %Queue{table: table, dropped: dropped, wake: wake} = Queue.get()
    state = %{config: config, table: table, dropped: dropped, wake: wake, failures: 0, timer: nil}

    {:ok, schedule(state, config.flush_interval_ms)}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {result, state} = flush_all(state)
    {:reply, result, state}
  end

  def handle_call(:stats, _from, state) do
    stats = %{buffered: :ets.info(state.table, :size), dropped: :counters.get(state.dropped, 1)}
    {:reply, stats, state}
  end

  @impl true
  def handle_info(:flush, state) do
    :atomics.put(state.wake, 1, 0)

    case flush_all(state) do
      {:ok, state} -> {:noreply, schedule(%{state | failures: 0}, state.config.flush_interval_ms)}
      {{:error, _reason}, state} -> {:noreply, back_off(state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # One last try, bounded so that shutdown is never held up.
    send_batch(state, min(state.config.receive_timeout_ms, @shutdown_flush_ms))
    :ok
  end

  # The token is in a closure and the lines are in the table, not here; this
  # only keeps a crash report short.
  @impl true
  def format_status(status), do: Map.replace_lazy(status, :state, &Map.take(&1, [:failures]))

  defp schedule(state, delay_ms) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :flush, delay_ms)}
  end

  defp back_off(state) do
    failures = state.failures + 1

    delay =
      min(state.config.flush_interval_ms * Integer.pow(2, min(failures, 10)), @max_backoff_ms)

    schedule(%{state | failures: failures}, delay)
  end

  # Sends batch after batch until the buffer is empty or one fails.
  defp flush_all(state) do
    case send_batch(state, state.config.receive_timeout_ms) do
      :empty -> {:ok, state}
      :sent -> flush_all(state)
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  defp send_batch(state, timeout_ms) do
    entries =
      :ets.select(
        state.table,
        [{{:"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}],
        state.config.batch_size
      )

    dropped = :counters.get(state.dropped, 1)

    case {entries, dropped} do
      {:"$end_of_table", 0} ->
        :empty

      {entries, dropped} ->
        {keys, lines} = unzip(entries)
        lines = if dropped > 0, do: lines ++ [dropped_notice(state, dropped)], else: lines

        case post(state.config, lines, timeout_ms) do
          :ok ->
            Enum.each(keys, &:ets.delete(state.table, &1))
            :counters.sub(state.dropped, 1, dropped)
            :sent

          {:rejected, status} ->
            # The collector will never take this batch: keeping it would block
            # every later one.
            Enum.each(keys, &:ets.delete(state.table, &1))

            Logger.error(
              "low_telemetry: the collector refused a batch (HTTP #{status}); #{length(keys)} log lines discarded"
            )

            :sent

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp unzip(:"$end_of_table"), do: {[], []}
  defp unzip({entries, _continuation}), do: Enum.unzip(entries)

  defp dropped_notice(state, dropped) do
    event = %{
      level: :warning,
      msg: {:string, "low_telemetry dropped #{dropped} log events: the buffer was full"},
      meta: %{time: System.os_time(:microsecond)}
    }

    Encoder.encode(event, state.config, Encoder.formatter(state.config))
  end

  defp post(%Config{} = config, lines, timeout_ms) do
    body = lines |> Enum.intersperse("\n") |> :zlib.gzip()

    request =
      Req.new(
        url: config.url,
        method: :post,
        body: body,
        headers: [
          {"authorization", "Bearer " <> config.token.()},
          {"content-type", "application/x-ndjson"},
          {"content-encoding", "gzip"}
        ],
        retry: false,
        redirect: false,
        decode_body: false,
        compressed: false,
        receive_timeout: timeout_ms,
        connect_options: connect_options(config.url, timeout_ms)
      )

    case Req.request(request) do
      {:ok, %Req.Response{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %Req.Response{status: status}} when status in [400, 401, 403, 404, 413, 415] ->
        {:rejected, status}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, _exception} ->
        {:error, :unreachable}
    end
  rescue
    _error -> {:error, :unreachable}
  catch
    _kind, _reason -> {:error, :unreachable}
  end

  # TLS 1.2 or newer, with the certificate checked against the system's roots.
  defp connect_options("https" <> _rest, timeout_ms),
    do: [timeout: timeout_ms, transport_opts: [versions: [:"tlsv1.3", :"tlsv1.2"]]]

  defp connect_options(_loopback_http, timeout_ms), do: [timeout: timeout_ms]
end
