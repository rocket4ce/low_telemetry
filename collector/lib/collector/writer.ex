defmodule Collector.Writer do
  @moduledoc """
  The single writer of one app's log files.

  One process per app keeps today's file open and appends each ingest request
  in one transaction. `write/3` returns only after the commit, so a slow disk
  slows the senders down instead of piling requests up in memory.

  The file is chosen by the collector's clock at the time of writing. When the
  UTC date changes, the old file is checkpointed and closed, and stays that way.

  Row ids are the arrival time in microseconds, bumped when needed so that they
  always grow. A file recreated after a lost disk therefore never reuses the
  ids of rows that are already in the journal, and the two can be merged.
  """

  use GenServer, restart: :transient

  alias Collector.{Config, Entry, LogFile, SafeLog}
  alias Exqlite.Sqlite3

  require Logger

  @registry Collector.WriterRegistry
  @supervisor Collector.WriterSupervisor
  @call_timeout 15_000
  @tick_ms 15_000

  @insert """
  INSERT INTO logs (id, ts, received_at, level, host, source, request_id, message, meta)
  VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
  """

  @doc """
  Appends `entries` to today's file of `app`. `app` must be a slug from the config.
  """
  @spec write(Config.t(), Config.slug(), [Entry.t()]) :: :ok | {:error, :unavailable}
  def write(%Config{} = config, app, entries) when is_list(entries),
    do: call(config, app, {:write, entries}, 2)

  @doc """
  Makes sure the writer of `app` no longer has the file of `date`/`kid` open,
  so that it can be archived. Never closes today's file under the active key.
  """
  @spec release(Config.t(), Config.slug(), Date.t(), Collector.Keys.kid()) ::
          :ok | {:error, :in_use | :unavailable}
  def release(%Config{} = config, app, %Date{} = date, kid) do
    case Registry.lookup(@registry, app) do
      [] -> :ok
      [_writer] -> call(config, app, {:release, date, kid}, 2)
    end
  end

  def start_link({%Config{} = config, app}),
    do: GenServer.start_link(__MODULE__, {config, app}, name: via(app))

  defp via(app), do: {:via, Registry, {@registry, app}}

  defp call(_config, _app, _request, 0), do: {:error, :unavailable}

  defp call(config, app, request, attempts_left) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {config, app}}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
    |> GenServer.call(request, @call_timeout)
  catch
    # The writer stopped between the lookup and the call, or timed out.
    :exit, _reason -> call(config, app, request, attempts_left - 1)
  end

  @impl true
  def init({config, app}) do
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :tick, @tick_ms)
    {:ok, %{config: config, app: app, date: nil, kid: nil, conn: nil, insert: nil, last_id: 0}}
  end

  # Every request goes through here so that a failure, whatever it is, ends in
  # a reply and a clean exit reason. Letting the callback crash would put the
  # request (log lines) and the state in the exit reason and in the crash log.
  @impl true
  def handle_call(request, _from, state) do
    {reply, state} = handle_request(request, state)
    {:reply, reply, state}
  catch
    kind, reason ->
      SafeLog.failure("writer #{state.app} crashed", kind, reason, __STACKTRACE__)
      {:stop, :crashed, {:error, :unavailable}, state}
  end

  defp handle_request({:write, entries}, state) do
    with {:ok, state} <- ensure_open(state, Config.today(state.config)),
         {:ok, state} <- insert_all(state, entries) do
      {:ok, state}
    else
      {:error, reason} ->
        Logger.error("writer #{state.app}: write failed (#{reason})")
        {{:error, :unavailable}, close(state)}
    end
  end

  defp handle_request({:release, date, kid}, state) do
    current? = date == Config.today(state.config) and kid == state.config.keys.active_kid

    cond do
      current? -> {{:error, :in_use}, state}
      state.date == date and state.kid == kid -> {:ok, close(state)}
      true -> {:ok, state}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)

    if state.date != nil and state.date != Config.today(state.config),
      do: {:noreply, close(state)},
      else: {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  # Second line of defence: whatever makes it into a crash report, it is not
  # the request, the state or an exception carrying either.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
    |> Map.replace_lazy(:reason, &SafeLog.scrub_reason/1)
    |> Map.replace_lazy(:state, fn
      %{app: app, date: date, kid: kid} -> %{app: app, date: date, kid: kid}
      _other -> :redacted
    end)
  end

  defp ensure_open(%{date: date, conn: conn} = state, date) when conn != nil, do: {:ok, state}

  defp ensure_open(state, today) do
    state = close(state)
    %Config{data_dir: data_dir, keys: keys} = state.config

    with {:ok, conn} <-
           LogFile.open(data_dir, keys, state.app, today, keys.active_kid, :readwrite) do
      prepare(state, conn, today, keys.active_kid)
    end
  end

  defp prepare(state, conn, date, kid) do
    with {:ok, insert} <- Sqlite3.prepare(conn, @insert),
         {:ok, [[last_id]]} <- LogFile.query(conn, "SELECT coalesce(max(id), 0) FROM logs") do
      {:ok,
       Map.merge(state, %{date: date, kid: kid, conn: conn, insert: insert, last_id: last_id})}
    else
      _error ->
        LogFile.close(conn)
        {:error, :prepare_failed}
    end
  end

  defp insert_all(state, []), do: {:ok, state}

  defp insert_all(%{conn: conn, insert: insert} = state, entries) do
    received_at = state.config.now_us.()
    first_id = max(state.last_id + 1, received_at)

    with :ok <- Sqlite3.execute(conn, "BEGIN IMMEDIATE"),
         {:ok, last_id} <- insert_each(conn, insert, entries, received_at, first_id),
         :ok <- Sqlite3.execute(conn, "COMMIT") do
      {:ok, %{state | last_id: last_id}}
    else
      _error ->
        Sqlite3.execute(conn, "ROLLBACK")
        {:error, :insert_failed}
    end
  end

  defp insert_each(_conn, _insert, [], _received_at, next_id), do: {:ok, next_id - 1}

  defp insert_each(conn, insert, [%Entry{} = entry | rest], received_at, id) do
    row = [
      id,
      entry.ts,
      received_at,
      Atom.to_string(entry.level),
      entry.host,
      entry.source,
      entry.request_id,
      entry.message,
      entry.meta
    ]

    with :ok <- Sqlite3.bind(insert, row),
         :done <- Sqlite3.step(conn, insert) do
      insert_each(conn, insert, rest, received_at, id + 1)
    else
      _error -> {:error, :insert_failed}
    end
  end

  defp close(%{conn: nil} = state), do: state

  defp close(%{conn: conn, insert: insert} = state) do
    Sqlite3.release(conn, insert)
    LogFile.close(conn)
    %{state | date: nil, kid: nil, conn: nil, insert: nil, last_id: 0}
  end
end
