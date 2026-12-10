defmodule Collector.LogFile do
  @moduledoc """
  One encrypted SQLite (SQLCipher) file holding the logs of one app for one day.

  Files are named `<data_dir>/<app>/<YYYY-MM-DD>.<kid>.db`, where `kid` is the
  master key the file key was derived from.

  No function here returns or raises anything that contains key material: the
  key only exists inside `open/3`, and every failure is reduced to an atom.
  """

  alias Collector.Keys
  alias Exqlite.Sqlite3

  @schema_version 1
  @busy_timeout_ms 5_000

  @schema [
    """
    CREATE TABLE logs (
      id          INTEGER PRIMARY KEY,
      ts          INTEGER NOT NULL,
      received_at INTEGER NOT NULL,
      level       TEXT NOT NULL CHECK (level IN
                    ('debug','info','notice','warning','error','critical','alert','emergency')),
      host        TEXT,
      source      TEXT NOT NULL,
      request_id  TEXT,
      message     TEXT NOT NULL,
      meta        TEXT CHECK (meta IS NULL OR json_valid(meta))
    ) STRICT
    """,
    "CREATE INDEX logs_ts ON logs(ts)",
    "CREATE INDEX logs_level_ts ON logs(level, ts)",
    "CREATE INDEX logs_request_id ON logs(request_id) WHERE request_id IS NOT NULL",
    "CREATE VIRTUAL TABLE logs_fts USING fts5(message, content='logs', content_rowid='id')",
    """
    CREATE TRIGGER logs_ai AFTER INSERT ON logs BEGIN
      INSERT INTO logs_fts(rowid, message) VALUES (new.id, new.message);
    END
    """
  ]

  @type conn :: Sqlite3.db()
  @type error ::
          :unknown_kid | :cannot_open | :bad_key_or_corrupt | :schema_too_new | :schema_failed

  @spec path(Path.t(), String.t(), Date.t(), Keys.kid()) :: Path.t()
  def path(data_dir, app, %Date{} = date, kid),
    do: Path.join([data_dir, app, "#{Date.to_iso8601(date)}.#{kid}.db"])

  @doc """
  Parses `<date>.<kid>.db` back into its parts.
  """
  @spec parse_name(String.t()) :: {:ok, Date.t(), Keys.kid()} | :error
  def parse_name(name) do
    with [date, kid, "db"] <- String.split(Path.basename(name), "."),
         {:ok, date} <- Date.from_iso8601(date),
         true <- Collector.Config.valid_kid?(kid) do
      {:ok, date, kid}
    else
      _other -> :error
    end
  end

  @doc """
  Every log file under `data_dir`, as `{app, date, kid}`, oldest first.
  """
  @spec list(Path.t()) :: [{String.t(), Date.t(), Keys.kid()}]
  def list(data_dir) do
    files =
      for app <- ls(data_dir),
          Collector.Config.valid_slug?(app),
          name <- ls(Path.join(data_dir, app)),
          {:ok, date, kid} <- [parse_name(name)],
          do: {app, date, kid}

    Enum.sort_by(files, fn {app, date, kid} -> {Date.to_erl(date), app, kid} end)
  end

  defp ls(directory) do
    case File.ls(directory) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  @doc """
  Opens the file of `app` for `date`, encrypted under `kid`.

  `:readwrite` creates the file and its schema when needed. `:readonly` needs
  the file to exist with its schema: a connection it returns can always be
  queried.
  """
  @spec open(Path.t(), Keys.t(), String.t(), Date.t(), Keys.kid(), :readwrite | :readonly) ::
          {:ok, conn()} | {:error, error()}
  def open(data_dir, %Keys{} = keys, app, %Date{} = date, kid, mode)
      when mode in [:readwrite, :readonly] do
    with {:ok, key_fun} <- Keys.db_key(keys, kid, app, date) do
      open_path(path(data_dir, app, date, kid), key_fun, mode)
    end
  end

  @doc false
  @spec open_path(Path.t(), Keys.key_fun(), :readwrite | :readonly) ::
          {:ok, conn()} | {:error, error()}
  def open_path(path, key_fun, mode) do
    with :ok <- prepare_directory(Path.dirname(path), mode),
         :ok <- prepare_file(path, mode),
         {:ok, conn} <- Sqlite3.open(path, mode: open_flags(mode)) do
      unlock_or_close(conn, key_fun, mode)
    else
      {:error, _reason} -> {:error, :cannot_open}
    end
  end

  defp unlock_or_close(conn, key_fun, mode) do
    case unlock_and_migrate(conn, key_fun, mode) do
      :ok ->
        {:ok, conn}

      {:error, reason} ->
        Sqlite3.close(conn)
        {:error, reason}
    end
  end

  @doc """
  Flushes the write-ahead log into the main file and closes it, leaving a
  single self-contained `.db`.
  """
  @spec close(conn(), :readwrite | :readonly) :: :ok
  def close(conn, mode \\ :readwrite) do
    if mode == :readwrite, do: Sqlite3.execute(conn, "PRAGMA wal_checkpoint(TRUNCATE)")
    Sqlite3.close(conn)
    :ok
  end

  @doc """
  Runs a statement for an operator: the column names, at most `limit` rows and
  whether there were more. A wrong statement gets SQLite's own message, which
  quotes the statement and never the data.
  """
  @spec select(conn(), String.t(), pos_integer()) ::
          {:ok, %{columns: [String.t()], rows: [list()], more?: boolean()}}
          | {:error, String.t()}
  def select(conn, sql, limit) when is_integer(limit) and limit > 0 do
    case Sqlite3.prepare(conn, sql) do
      {:ok, statement} ->
        try do
          with {:ok, columns} <- Sqlite3.columns(conn, statement),
               {:ok, rows} <- first_rows(conn, statement, limit + 1) do
            {:ok, %{columns: columns, rows: Enum.take(rows, limit), more?: length(rows) > limit}}
          else
            {:error, reason} -> {:error, to_string(reason)}
          end
        after
          Sqlite3.release(conn, statement)
        end

      {:error, reason} ->
        {:error, to_string(reason)}
    end
  end

  defp first_rows(conn, statement, count) do
    case Sqlite3.multi_step(conn, statement, count) do
      {:rows, rows} -> {:ok, rows}
      {:done, rows} -> {:ok, rows}
      :busy -> {:error, "the file is busy"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Runs a statement and returns its rows.
  """
  @spec query(conn(), String.t(), list()) :: {:ok, [list()]} | {:error, :query_failed}
  def query(conn, sql, args \\ []) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, statement} ->
        try do
          with :ok <- Sqlite3.bind(statement, args),
               {:ok, rows} <- Sqlite3.fetch_all(conn, statement) do
            {:ok, rows}
          else
            _error -> {:error, :query_failed}
          end
        after
          Sqlite3.release(conn, statement)
        end

      {:error, _reason} ->
        {:error, :query_failed}
    end
  end

  @doc """
  Stops the boot unless the SQLite library linked into exqlite is SQLCipher
  with FTS5. Without this, a mislinked build would write plain files.
  """
  @spec assert_cipher!() :: :ok
  def assert_cipher! do
    {:ok, conn} = Sqlite3.open(":memory:")

    try do
      case query(conn, "PRAGMA cipher_version") do
        {:ok, [[version]]} when is_binary(version) and version != "" -> :ok
        _other -> raise "exqlite is not linked against SQLCipher; refusing to store plain logs"
      end

      case query(
             conn,
             "SELECT 1 FROM pragma_compile_options WHERE compile_options = 'ENABLE_FTS5'"
           ) do
        {:ok, [[1]]} -> :ok
        _other -> raise "the linked SQLCipher was built without FTS5"
      end
    after
      Sqlite3.close(conn)
    end
  end

  defp open_flags(:readwrite), do: [:readwrite, :create]
  defp open_flags(:readonly), do: [:readonly]

  defp prepare_directory(_directory, :readonly), do: :ok

  defp prepare_directory(directory, :readwrite) do
    with :ok <- File.mkdir_p(directory), do: File.chmod(directory, 0o700)
  end

  # SQLite gives its -wal and -shm files the permissions of the main file, so
  # the main file has to be private before SQLite first opens it.
  defp prepare_file(_path, :readonly), do: :ok

  defp prepare_file(path, :readwrite) do
    with :ok <- File.touch(path), do: File.chmod(path, 0o600)
  end

  defp unlock_and_migrate(conn, key_fun, mode) do
    with :ok <- unlock(conn, key_fun),
         # A reader waits for a writer that holds the file, instead of failing.
         :ok <- Sqlite3.set_busy_timeout(conn, @busy_timeout_ms),
         :ok <- verify_key(conn) do
      if mode == :readwrite, do: migrate(conn), else: check_schema(conn)
    end
  end

  # A reader can arrive after the writer created the file and before it
  # created the tables. The version is set in the same transaction as the
  # tables, so a file without it is not a log file yet.
  defp check_schema(conn) do
    case query(conn, "PRAGMA user_version") do
      {:ok, [[@schema_version]]} -> :ok
      {:ok, [[version]]} when version > @schema_version -> {:error, :schema_too_new}
      _not_yet -> {:error, :cannot_open}
    end
  end

  # `PRAGMA key` has to be the first statement on the connection. A raw key
  # (x'..') skips SQLCipher's passphrase stretching, which is safe because the
  # key is 256 random-derived bits, not a password.
  defp unlock(conn, key_fun) do
    pragma = ["PRAGMA key = \"x'", Base.encode16(key_fun.(), case: :lower), "'\""]

    with :ok <- Sqlite3.execute(conn, IO.iodata_to_binary(pragma)),
         :ok <- Sqlite3.execute(conn, "PRAGMA cipher_memory_security = ON") do
      :ok
    else
      _error -> {:error, :cannot_open}
    end
  end

  # SQLCipher accepts any key; a wrong one only fails on the first real read.
  defp verify_key(conn) do
    case query(conn, "SELECT count(*) FROM sqlite_master") do
      {:ok, [[_count]]} -> :ok
      {:error, :query_failed} -> {:error, :bad_key_or_corrupt}
    end
  end

  defp migrate(conn) do
    with :ok <- Sqlite3.execute(conn, "PRAGMA journal_mode = WAL"),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL"),
         {:ok, [[version]]} <- query(conn, "PRAGMA user_version") do
      cond do
        version == @schema_version -> :ok
        version == 0 -> create_schema(conn)
        true -> {:error, :schema_too_new}
      end
    else
      _error -> {:error, :schema_failed}
    end
  end

  defp create_schema(conn) do
    statements =
      ["BEGIN IMMEDIATE"] ++ @schema ++ ["PRAGMA user_version = #{@schema_version}", "COMMIT"]

    result =
      Enum.reduce_while(statements, :ok, fn sql, :ok ->
        case Sqlite3.execute(conn, sql) do
          :ok -> {:cont, :ok}
          {:error, _reason} -> {:halt, {:error, :schema_failed}}
        end
      end)

    if result != :ok, do: Sqlite3.execute(conn, "ROLLBACK")
    result
  end
end
