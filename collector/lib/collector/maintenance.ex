defmodule Collector.Maintenance do
  @moduledoc """
  The collector's background work, one step at a time in a single process:

    * every `journal_interval_ms`: ship new rows of every unarchived file;
    * every minute: archive files that are finished, then free old local files.

  Doing it all in one place means a file is never shipped and archived at once.
  A failure is logged and tried again on the next round; nothing here can stop
  logs from being accepted.
  """

  use GenServer

  alias Collector.{Archiver, Config, Journal, LogFile, Recovery, Retention, SafeLog}

  require Logger

  @housekeeping_ms 60_000

  def start_link(%Config{} = config),
    do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc """
  Runs a step now and waits for it. Returns what the step did.
  """
  @spec run_now(:ship | :archive | :retention) :: term()
  def run_now(step) when step in [:ship, :archive, :retention],
    do: GenServer.call(__MODULE__, {:run, step}, :infinity)

  @impl true
  def init(config) do
    Process.send_after(self(), :ship, config.journal_interval_ms)
    Process.send_after(self(), :housekeeping, @housekeeping_ms)
    {:ok, %{config: config, cursors: %{}}}
  end

  @impl true
  def handle_call({:run, step}, _from, state) do
    {result, state} = run(step, state)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:ship, state) do
    Process.send_after(self(), :ship, state.config.journal_interval_ms)
    {_result, state} = run(:ship, state)
    {:noreply, state}
  end

  def handle_info(:housekeeping, state) do
    Process.send_after(self(), :housekeeping, @housekeeping_ms)
    {_result, state} = run(:archive, state)
    {_result, state} = run(:retention, state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The state holds no row data, but the config is long: keep reports short.
  @impl true
  def format_status(status), do: Map.replace_lazy(status, :state, &Map.take(&1, [:cursors]))

  defp run(step, state) do
    do_run(step, state)
  catch
    kind, reason ->
      SafeLog.failure("maintenance #{step} crashed", kind, reason, __STACKTRACE__)
      {{:error, :crashed}, state}
  end

  # Ships every file that is not archived. Returns `%{file => :ok | {:error, reason}}`.
  defp do_run(:ship, state) do
    Enum.reduce(unarchived(state.config), {%{}, state}, fn file, {results, state} ->
      case ship(state, file) do
        {:ok, cursor, _caught_up?} ->
          {Map.put(results, file, :ok), put_in(state.cursors[file], cursor)}

        {:error, reason} ->
          warn("journal", file, reason)
          # Read the position from the store again next time.
          {Map.put(results, file, {:error, reason}),
           %{state | cursors: Map.delete(state.cursors, file)}}
      end
    end)
  end

  # Archives every finished file, once its journal is complete.
  defp do_run(:archive, state) do
    today = Config.today(state.config)
    active_kid = state.config.keys.active_kid

    finished =
      for {_app, date, kid} = file <- unarchived(state.config),
          Date.compare(date, today) == :lt or kid != active_kid,
          do: file

    Enum.reduce(finished, {%{}, state}, fn file, {results, state} ->
      result =
        with :ok <- recovered(state.config, file),
             :ok <-
               Collector.Writer.release(state.config, elem(file, 0), elem(file, 1), elem(file, 2)),
             {:ok, _cursor, true} <- ship(state, file),
             :ok <- Archiver.archive(state.config, file) do
          Logger.info("archived #{describe(file)}")
          :ok
        else
          {:ok, _cursor, false} -> {:error, :journal_behind}
          {:error, reason} -> {:error, reason}
        end

      if result != :ok, do: warn("archive", file, elem(result, 1))
      {Map.put(results, file, result), %{state | cursors: Map.delete(state.cursors, file)}}
    end)
  end

  defp do_run(:retention, state) do
    deleted = Retention.sweep(state.config)
    Enum.each(deleted, &Logger.info("deleted local copy of #{describe(&1)}"))
    {deleted, state}
  end

  # An archive stands for the whole day: a file still waiting for rows from
  # its journal is not one yet.
  defp recovered(config, file),
    do: if(Recovery.pending?(config, file), do: {:error, :recovering}, else: :ok)

  defp ship(state, file) do
    with {:ok, cursor} <- fetch_cursor(state, file) do
      Journal.ship(state.config, file, cursor)
    end
  end

  defp fetch_cursor(state, file) do
    case state.cursors do
      %{^file => cursor} -> {:ok, cursor}
      %{} -> Journal.cursor(state.config, file)
    end
  end

  defp unarchived(config) do
    for {app, date, kid} = file <- LogFile.list(config.data_dir),
        not Archiver.archived?(LogFile.path(config.data_dir, app, date, kid)),
        do: file
  end

  defp warn(what, file, reason),
    do: Logger.warning("#{what} of #{describe(file)} failed (#{reason}); will retry")

  defp describe({app, date, kid}), do: "#{app}/#{Date.to_iso8601(date)}.#{kid}"
end
