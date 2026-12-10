defmodule Collector.Recovery do
  @moduledoc """
  Brings back what a lost disk held.

  At boot, before any log is accepted, it looks in the store for journals of
  files that are neither on the local disk nor archived, and rebuilds them.
  With an intact disk it finds nothing to do.

  If the store cannot be reached, the collector starts anyway and this keeps
  trying: rebuilding a file later is safe, because rows keep their ids and new
  rows always get higher ones.

  Until a file has all its rows back it is marked on disk as pending, and a
  pending file is never archived: an archive is taken as the whole day, and
  the journal it would replace does not last. A journal that cannot be read
  (a missing key, an altered segment) keeps its file pending, and is tried
  again at every boot, until someone looks at it.
  """

  use GenServer

  alias Collector.{Archiver, Config, Journal, LogFile, ObjectStore}

  require Logger

  @retry_ms 60_000

  def start_link(%Config{} = config),
    do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Whether nothing is left to try again. `false` while the store is unreachable."
  @spec done?() :: boolean()
  def done?, do: GenServer.call(__MODULE__, :done?)

  @doc """
  Whether `file` may still lack rows that only its journal has: either its
  rebuild has not succeeded, or it is not known yet which files need one.
  """
  @spec pending?(Config.t(), Journal.file()) :: boolean()
  def pending?(%Config{} = config, {app, date, kid}) do
    File.exists?(unknown_marker(config)) or
      File.exists?(marker(LogFile.path(config.data_dir, app, date, kid)))
  end

  # Next to the file: its rebuild was started and has not succeeded.
  defp marker(db_path), do: String.replace_suffix(db_path, ".db", ".recovering")

  # In the data directory: the store has not been asked yet what is missing.
  defp unknown_marker(config), do: Path.join(config.data_dir, ".recovery-pending")

  @impl true
  def init(config) do
    File.write!(unknown_marker(config), "")

    # What was on disk before this boot wrote anything: whole, or left
    # pending by an earlier boot.
    {pending, present} =
      config.data_dir
      |> LogFile.list()
      |> Enum.split_with(fn {app, date, kid} ->
        File.exists?(marker(LogFile.path(config.data_dir, app, date, kid)))
      end)

    state = %{config: config, present: MapSet.new(present), pending: pending, done?: false}
    {:ok, attempt(state)}
  end

  @impl true
  def handle_call(:done?, _from, state), do: {:reply, state.done?, state}

  @impl true
  def handle_info(:retry, state), do: {:noreply, attempt(state)}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: Map.replace_lazy(status, :state, &Map.take(&1, [:done?]))

  defp attempt(state) do
    with {:ok, files} <- missing_files(state),
         # Marked before the first one is touched, so that from here on the
         # markers alone say what is pending.
         :ok <- Enum.each(files, &mark(state.config, &1)),
         :ok <- release_orphans(state, state.pending -- files),
         _ = File.rm(unknown_marker(state.config)),
         {:ok, state} <- restore_all(state, files) do
      %{state | done?: true}
    else
      {:error, :unavailable, state} -> retry_later(state)
      {:error, :unavailable} -> retry_later(state)
    end
  end

  defp retry_later(state) do
    Logger.warning("recovery: the object store is unreachable; will retry")
    Process.send_after(self(), :retry, @retry_ms)
    state
  end

  defp mark(config, {app, date, kid}) do
    path = marker(LogFile.path(config.data_dir, app, date, kid))
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
  end

  # Pending files whose journal no longer exists in the store (it is kept for
  # a few days only): what they hold is all that is left of that day, and
  # archiving it is the only way to keep it.
  defp release_orphans(%{config: config}, files) do
    Enum.reduce_while(files, :ok, fn {app, date, kid}, :ok ->
      case ObjectStore.list(config.object_store, Journal.prefix(app, date, kid)) do
        {:ok, []} ->
          File.rm!(marker(LogFile.path(config.data_dir, app, date, kid)))

          Logger.error(
            "recovery: the journal of #{app}/#{date}.#{kid} is gone from the store; the file will be archived with the rows it has"
          )

          {:cont, :ok}

        {:ok, _segments} ->
          {:cont, :ok}

        {:error, :unavailable} ->
          {:halt, {:error, :unavailable}}
      end
    end)
  end

  # A rebuilt file counts as present from then on, so a later attempt does not
  # do it again.
  defp restore_all(state, files) do
    Enum.reduce_while(files, {:ok, state}, fn file, {:ok, state} ->
      case restore(state.config, file) do
        :ok -> {:cont, {:ok, %{state | present: MapSet.put(state.present, file)}}}
        {:error, :unavailable} -> {:halt, {:error, :unavailable, state}}
        {:error, _unreadable} -> {:cont, {:ok, state}}
      end
    end)
  end

  # Files with a journal in the store that this disk did not have and that
  # were never archived.
  defp missing_files(%{config: config} = state) do
    with {:ok, app_prefixes} <- ObjectStore.list_prefixes(config.object_store, "journal/") do
      Enum.reduce_while(app_prefixes, {:ok, []}, &collect_missing(state, &1, &2))
    end
  end

  defp collect_missing(state, app_prefix, {:ok, acc}) do
    case missing_files_of_app(state, app_prefix) do
      {:ok, files} -> {:cont, {:ok, acc ++ files}}
      {:error, :unavailable} -> {:halt, {:error, :unavailable}}
    end
  end

  defp missing_files_of_app(%{config: config, present: present}, app_prefix) do
    with {:ok, file_prefixes} <- ObjectStore.list_prefixes(config.object_store, app_prefix) do
      unarchived(config.object_store, candidates(config, present, file_prefixes))
    end
  end

  defp candidates(config, present, file_prefixes) do
    for prefix <- file_prefixes,
        ["journal", app, name] = Path.split(prefix),
        Config.valid_slug?(app),
        {:ok, date, kid} <- [LogFile.parse_name(name <> ".db")],
        file = {app, date, kid},
        not MapSet.member?(present, file),
        known_key?(config, file),
        do: file
  end

  defp known_key?(config, {app, date, kid}) do
    if kid in config.keys.kids do
      true
    else
      Logger.error("recovery: #{app}/#{date}.#{kid} needs key #{kid}, which is not in LT_KEYS")
      false
    end
  end

  defp unarchived(store, files) do
    Enum.reduce_while(files, {:ok, []}, fn {app, date, kid} = file, {:ok, acc} ->
      case ObjectStore.head(store, Archiver.key(app, date, kid)) do
        {:error, :not_found} -> {:cont, {:ok, acc ++ [file]}}
        {:ok, _archived} -> {:cont, {:ok, acc}}
        {:error, :unavailable} -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  defp restore(config, {app, date, kid} = file) do
    case Journal.restore(config, file) do
      {:ok, rows} ->
        File.rm!(marker(LogFile.path(config.data_dir, app, date, kid)))
        Logger.warning("recovery: rebuilt #{app}/#{date}.#{kid} from its journal (#{rows} rows)")

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, reason} ->
        Logger.error(
          "recovery: could not rebuild #{app}/#{date}.#{kid} (#{reason}); it stays pending and will not be archived"
        )

        {:error, reason}
    end
  end
end
