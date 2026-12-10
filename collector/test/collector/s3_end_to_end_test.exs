defmodule Collector.S3EndToEndTest do
  @moduledoc """
  The whole path against a real S3-compatible bucket: ingest, journal, lost
  disk, rebuild, archive. Runs only when `LT_TEST_S3_HOST` is set.
  """

  use Collector.Case, async: false

  alias Collector.{Archiver, Maintenance, ObjectStore}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @moduletag :s3

  setup %{tmp_dir: tmp_dir} do
    {now_us, set_clock} = fake_clock(~U[2026-12-10 12:00:00.000000Z])

    # An app name of its own keeps runs against a shared bucket apart.
    app = "e2e_#{System.unique_integer([:positive])}_#{rem(System.os_time(:second), 100_000)}"
    setup = new_setup(tmp_dir, now_us: now_us, apps: [app])

    store =
      ObjectStore.S3.new(
        bucket: System.fetch_env!("LT_TEST_S3_BUCKET"),
        host: System.fetch_env!("LT_TEST_S3_HOST"),
        region: System.get_env("LT_TEST_S3_REGION", "us-east-1"),
        access_key_id: System.fetch_env!("LT_TEST_S3_ACCESS_KEY_ID"),
        secret_access_key: System.fetch_env!("LT_TEST_S3_SECRET_ACCESS_KEY"),
        scheme: System.get_env("LT_TEST_S3_SCHEME", "http://"),
        port: String.to_integer(System.get_env("LT_TEST_S3_PORT", "9000"))
      )

    config = %{setup.config | object_store: store}

    %{
      config: config,
      app: app,
      token: setup.tokens[app],
      masters: setup.masters,
      set_clock: set_clock,
      url: start_collector(config)
    }
  end

  test "logs survive a lost disk and end up archived", context do
    %{config: config, app: app, token: token, url: url, set_clock: set_clock} = context
    day = ~D[2026-12-10]
    marker = "MARKER-" <> Base.encode16(:crypto.strong_rand_bytes(12))

    assert %{status: 204} = post(url, token, contract("valid.ndjson"))
    assert %{status: 204} = post(url, token, line(marker))
    assert Maintenance.run_now(:ship) == %{{app, day, "k1"} => :ok}

    expected = all_rows(config, app, day)
    assert length(expected) == 9

    # What sits in the bucket is unreadable.
    {:ok, [segment_key]} = ObjectStore.list(config.object_store, "journal/#{app}/")
    {:ok, sealed} = ObjectStore.get(config.object_store, segment_key)
    refute sealed =~ marker

    # The disk is lost; the next boot rebuilds the file from the bucket.
    stop_collector()
    File.rm_rf!(config.data_dir)
    url = start_collector(config)
    assert all_rows(config, app, day) == expected

    # The day ends: one more line arrives, then the file is archived whole.
    assert %{status: 204} = post(url, token, line("last line of the day"))
    set_clock.(~U[2026-12-11 00:01:00.000000Z])
    assert %{{^app, ^day, "k1"} => :ok} = Maintenance.run_now(:archive)

    path = LogFile.path(config.data_dir, app, day, "k1")
    assert Archiver.archived?(path)

    {:ok, archived} = ObjectStore.get(config.object_store, Archiver.key(app, day, "k1"))
    assert archived == File.read!(path)
    refute archived =~ marker

    # The archived object opens with the file's key and holds every row.
    copy = Path.join(context.tmp_dir, "downloaded.db")
    File.write!(copy, archived)
    {:ok, key} = Keys.db_key(config.keys, "k1", app, day)
    {:ok, conn} = LogFile.open_path(copy, key, :readonly)
    assert {:ok, [[10]]} = LogFile.query(conn, "SELECT count(*) FROM logs")
    LogFile.close(conn, :readonly)
  end

  @script Path.expand("../../../scripts/lt-query", __DIR__)

  test "scripts/lt-query reads an archived day the way an operator would", context do
    %{config: config, app: app, token: token, url: url, set_clock: set_clock} = context
    day = ~D[2026-12-10]
    sql = "SELECT id, ts, level, hex(message) FROM logs ORDER BY id"

    assert %{status: 204} = post(url, token, contract("valid.ndjson"))
    set_clock.(~U[2026-12-11 00:01:00.000000Z])
    assert %{{^app, ^day, "k1"} => :ok} = Maintenance.run_now(:archive)

    expected = config |> rows(app, day, sql) |> Enum.map_join(&(Enum.join(&1, "|") <> "\n"))

    # A second key in the ring, under which nothing was written that day.
    keys = "k0:#{Base.encode64(random_key())},k1:#{Base.encode64(context.masters["k1"])}"
    title = "-- #{app} 2026-12-10 (key k1)\n"
    assert lt_query([app, "2026-12-10", sql], keys) == {title <> expected, 0}

    # Without a statement it is a sqlcipher shell, here fed from a pipe.
    assert lt_query([app, "2026-12-10"], keys, "SELECT count(*) FROM logs;") ==
             {title <> "8\n", 0}

    # The archive cannot be changed through it, not even the downloaded copy.
    assert {output, status} = lt_query([app, "2026-12-10", "DELETE FROM logs"], keys)
    assert status != 0
    assert output =~ "readonly"

    assert {output, 1} = lt_query([app, "2026-12-09", sql], keys)
    assert output =~ "no archive of #{app} for 2026-12-09"

    # With another key the file is noise, and no key or credential is echoed.
    wrong_keys = "k1:#{Base.encode64(random_key())}"
    assert {output, status} = lt_query([app, "2026-12-10", sql], wrong_keys)
    assert status != 0
    assert output =~ "file is not a database"
    refute output =~ "|info|"
    refute output =~ wrong_keys
    refute output =~ System.fetch_env!("LT_TEST_S3_SECRET_ACCESS_KEY")
  end

  # Runs the script the way a terminal would; returns what it printed, errors included.
  defp lt_query(args, keys, stdin \\ "") do
    System.cmd("sh", ["-c", ~s(printf '%s' "$LT_STDIN" | "$0" "$@" 2>&1), @script | args],
      env: [
        {"LT_STDIN", stdin},
        {"LT_KEYS", keys},
        {"LT_S3_BUCKET", System.fetch_env!("LT_TEST_S3_BUCKET")},
        {"LT_S3_HOST", System.fetch_env!("LT_TEST_S3_HOST")},
        {"LT_S3_REGION", System.get_env("LT_TEST_S3_REGION", "us-east-1")},
        {"LT_S3_ACCESS_KEY_ID", System.fetch_env!("LT_TEST_S3_ACCESS_KEY_ID")},
        {"LT_S3_SECRET_ACCESS_KEY", System.fetch_env!("LT_TEST_S3_SECRET_ACCESS_KEY")},
        {"LT_S3_SCHEME", System.get_env("LT_TEST_S3_SCHEME", "http://")},
        {"LT_S3_PORT", System.get_env("LT_TEST_S3_PORT", "9000")}
      ]
    )
  end
end
