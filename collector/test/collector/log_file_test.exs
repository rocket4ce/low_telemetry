defmodule Collector.LogFileTest do
  use Collector.Case, async: true

  @moduletag :tmp_dir

  @date ~D[2026-12-10]

  setup %{tmp_dir: tmp_dir} do
    new_setup(tmp_dir, masters: %{"k1" => random_key(), "k2" => random_key()})
  end

  defp insert(conn, message) do
    {:ok, []} =
      LogFile.query(
        conn,
        "INSERT INTO logs (ts, received_at, level, source, message) VALUES (1, 1, 'info', 'logger', ?1)",
        [message]
      )
  end

  test "the linked SQLite is SQLCipher with FTS5" do
    assert LogFile.assert_cipher!() == :ok
  end

  test "names files by app, date and key id", %{config: config} do
    path = LogFile.path(config.data_dir, "shop", @date, "k1")

    assert path == Path.join([config.data_dir, "shop", "2026-12-10.k1.db"])
    assert LogFile.parse_name(path) == {:ok, @date, "k1"}
    assert LogFile.parse_name("2026-12-10.k1.db-wal") == :error
    assert LogFile.parse_name("2026-13-40.k1.db") == :error
    assert LogFile.parse_name("notes.txt") == :error
  end

  test "nothing readable reaches the disk", %{config: config} do
    marker = "MARKER-" <> Base.encode16(:crypto.strong_rand_bytes(12))

    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, marker)

    path = LogFile.path(config.data_dir, "shop", @date, "k1")

    # While open, the row lives in the write-ahead log; after close, in the main file.
    for file <- [path, path <> "-wal"], File.exists?(file) do
      refute File.read!(file) =~ marker
      refute File.read!(file) =~ "CREATE TABLE"
    end

    LogFile.close(conn)

    contents = File.read!(path)
    refute String.starts_with?(contents, "SQLite format 3")
    refute contents =~ marker
    refute contents =~ "CREATE TABLE"
    refute File.exists?(path <> "-wal")

    assert rows(config, "shop", @date, "SELECT message FROM logs", [], "k1") == [[marker]]
  end

  test "files are private to the collector's user", %{config: config} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, "a row, so that the write-ahead log exists")

    path = LogFile.path(config.data_dir, "shop", @date, "k1")

    for file <- [path, path <> "-wal", path <> "-shm"] do
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600,
             "#{Path.basename(file)} is not private"
    end

    assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
    LogFile.close(conn)
  end

  test "the wrong key cannot open a file", %{config: config, tmp_dir: tmp_dir} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    LogFile.close(conn)

    path = LogFile.path(config.data_dir, "shop", @date, "k1")
    other = new_setup(tmp_dir).config.keys
    {:ok, other_master} = Keys.db_key(other, "k1", "shop", @date)
    {:ok, other_app} = Keys.db_key(config.keys, "k1", "backoffice", @date)
    {:ok, other_day} = Keys.db_key(config.keys, "k1", "shop", Date.add(@date, 1))
    {:ok, other_kid} = Keys.db_key(config.keys, "k2", "shop", @date)

    for key <- [other_master, other_app, other_day, other_kid] do
      assert LogFile.open_path(path, key, :readonly) == {:error, :bad_key_or_corrupt}
      assert LogFile.open_path(path, key, :readwrite) == {:error, :bad_key_or_corrupt}
    end

    assert LogFile.open(config.data_dir, config.keys, "shop", @date, "k9", :readonly) ==
             {:error, :unknown_kid}
  end

  test "a file without a key is not a database to plain SQLite tools", %{config: config} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    LogFile.close(conn)

    path = LogFile.path(config.data_dir, "shop", @date, "k1")
    {:ok, plain} = Exqlite.Sqlite3.open(path, mode: :readonly)

    assert LogFile.query(plain, "SELECT count(*) FROM sqlite_master") == {:error, :query_failed}
    Exqlite.Sqlite3.close(plain)
  end

  test "reopening keeps the data and the schema", %{config: config} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, "first")
    LogFile.close(conn)

    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, "second")
    assert {:ok, [[1]]} = LogFile.query(conn, "PRAGMA user_version")
    assert {:ok, [["wal"]]} = LogFile.query(conn, "PRAGMA journal_mode")
    LogFile.close(conn)

    assert rows(config, "shop", @date, "SELECT message FROM logs ORDER BY id", [], "k1") ==
             [["first"], ["second"]]
  end

  test "the schema rejects what the code should never write", %{config: config} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)

    insert =
      "INSERT INTO logs (ts, received_at, level, source, message, meta) VALUES (?1, 1, ?2, 'logger', 'm', ?3)"

    assert {:ok, []} = LogFile.query(conn, insert, [1, "info", ~s({"a":1})])
    assert {:error, :query_failed} = LogFile.query(conn, insert, [1, "warn", nil])
    assert {:error, :query_failed} = LogFile.query(conn, insert, [1, "info", "not json"])
    assert {:error, :query_failed} = LogFile.query(conn, insert, ["text", "info", nil])

    LogFile.close(conn)
  end

  test "full-text search follows inserts", %{config: config} do
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, "connection timeout while calling the payments gateway")
    insert(conn, "user signed in")

    assert {:ok, [["connection timeout while calling the payments gateway"]]} =
             LogFile.query(
               conn,
               "SELECT logs.message FROM logs JOIN logs_fts ON logs_fts.rowid = logs.id WHERE logs_fts MATCH ?1",
               ["timeout"]
             )

    LogFile.close(conn)
  end

  test "a reader that arrives while a file is being created finds nothing to open", %{
    config: config
  } do
    # The writer creates the file first and its tables a moment later.
    path = LogFile.path(config.data_dir, "shop", @date, "k1")
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)

    assert LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readonly) ==
             {:error, :cannot_open}

    {:ok, conn} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readwrite)
    insert(conn, "written")
    {:ok, reader} = LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readonly)
    assert {:ok, [["written"]]} = LogFile.query(reader, "SELECT message FROM logs")
    LogFile.close(reader, :readonly)
    LogFile.close(conn)
  end

  test "a read-only open does not create files", %{config: config} do
    assert LogFile.open(config.data_dir, config.keys, "shop", @date, "k1", :readonly) ==
             {:error, :cannot_open}

    refute File.exists?(Path.join(config.data_dir, "shop"))
  end
end
