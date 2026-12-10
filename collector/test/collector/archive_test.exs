defmodule Collector.ArchiveTest do
  @moduledoc """
  The life of a file after its day ends: archived, confirmed, and only then
  removed from the local disk.
  """

  use Collector.Case, async: false

  import ExUnit.CaptureLog

  alias Collector.{Archiver, Maintenance, ObjectStore, Recovery}

  @moduletag :tmp_dir
  @moduletag :capture_log

  @day ~D[2026-12-10]
  @next_day ~D[2026-12-11]
  @file_id {"shop", @day, "k1"}
  @archive_key "archive/shop/2026/12/2026-12-10.k1.db"

  setup %{tmp_dir: tmp_dir} do
    {now_us, set_clock} = fake_clock(~U[2026-12-10 12:00:00.000000Z])
    setup = new_setup(tmp_dir, now_us: now_us, retention_days: 3)

    {store, set_store_up} = Collector.TestStore.new(setup.config.object_store)
    config = %{setup.config | object_store: store}

    Map.merge(setup, %{
      config: config,
      url: start_collector(config),
      set_clock: set_clock,
      set_store_up: set_store_up
    })
  end

  defp ingest(url, tokens, messages) do
    assert %{status: 204} =
             post(url, tokens["shop"], Enum.map_join(List.wrap(messages), "\n", &line/1))
  end

  defp local_path(config, date \\ @day, kid \\ "k1"),
    do: LogFile.path(config.data_dir, "shop", date, kid)

  defp sha256(path), do: :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)

  test "today's file is left alone", %{url: url, config: config, tokens: tokens} do
    ingest(url, tokens, "still being written")

    assert Maintenance.run_now(:archive) == %{}
    assert stored(config, "archive/") == []
    refute Archiver.archived?(local_path(config))
  end

  test "a finished day is uploaded as it is and confirmed", context do
    %{url: url, config: config, tokens: tokens, set_clock: set_clock} = context
    ingest(url, tokens, ["one", "two"])
    expected = all_rows(config, "shop", @day)

    set_clock.(~U[2026-12-11 00:00:30.000000Z])
    assert Maintenance.run_now(:archive) == %{@file_id => :ok}

    assert [{@archive_key, archived}] = stored(config, "archive/")
    assert File.read!(archived) == File.read!(local_path(config))

    assert {:ok, %{size: size, sha256: sha256}} =
             ObjectStore.head(config.object_store, @archive_key)

    assert size == File.stat!(local_path(config)).size
    assert sha256 == sha256(local_path(config))

    assert File.read!(Archiver.marker(local_path(config))) ==
             "#{@archive_key} #{size} #{sha256}\n"

    # Still encrypted, and still a database for whoever has the key.
    refute File.read!(archived) =~ "SQLite format 3"
    {:ok, key} = Keys.db_key(config.keys, "k1", "shop", @day)
    {:ok, conn} = LogFile.open_path(archived, key, :readonly)
    assert {:ok, [[2]]} = LogFile.query(conn, "SELECT count(*) FROM logs")
    LogFile.close(conn, :readonly)

    # The local copy stays readable until retention removes it.
    assert all_rows(config, "shop", @day) == expected

    # Archiving is done once.
    assert Maintenance.run_now(:archive) == %{}
  end

  test "rows not yet in the journal are shipped before archiving", context do
    %{url: url, config: config, tokens: tokens, set_clock: set_clock} = context
    ingest(url, tokens, "shipped during the day")
    Maintenance.run_now(:ship)
    ingest(url, tokens, "arrived just before midnight")

    set_clock.(~U[2026-12-11 00:00:30.000000Z])
    Maintenance.run_now(:archive)

    assert length(stored(config, "journal/shop/2026-12-10.k1/")) == 2
  end

  test "an archived file is not shipped again", context do
    %{url: url, tokens: tokens, set_clock: set_clock} = context
    ingest(url, tokens, "yesterday")
    set_clock.(~U[2026-12-11 00:00:30.000000Z])
    Maintenance.run_now(:archive)
    ingest(url, tokens, "today")

    assert Maintenance.run_now(:ship) == %{{"shop", @next_day, "k1"} => :ok}
  end

  test "with the store down nothing is marked, and it is done later", context do
    %{url: url, config: config, tokens: tokens, set_clock: set_clock, set_store_up: set_store_up} =
      context

    ingest(url, tokens, "one")
    set_clock.(~U[2026-12-11 00:00:30.000000Z])

    set_store_up.(false)
    assert Maintenance.run_now(:archive) == %{@file_id => {:error, :unavailable}}
    refute Archiver.archived?(local_path(config))

    # Without the marker, even a very old file is kept.
    set_clock.(~U[2027-06-01 00:00:00.000000Z])
    assert Maintenance.run_now(:retention) == []
    assert File.exists?(local_path(config))

    set_store_up.(true)
    assert Maintenance.run_now(:archive) == %{@file_id => :ok}
    assert Archiver.archived?(local_path(config))
  end

  test "a copy the store did not keep whole is not trusted", context do
    %{url: url, config: config, tokens: tokens, set_clock: set_clock, set_store_up: set_store} =
      context

    ingest(url, tokens, "one")
    set_clock.(~U[2026-12-11 00:00:30.000000Z])

    set_store.(:truncating)
    assert Maintenance.run_now(:archive) == %{@file_id => {:error, :mismatch}}
    refute Archiver.archived?(local_path(config))

    set_store.(:up)
    assert Maintenance.run_now(:archive) == %{@file_id => :ok}
    assert [{@archive_key, archived}] = stored(config, "archive/")
    assert File.read!(archived) == File.read!(local_path(config))
  end

  test "a corrupted file is not archived", context do
    %{url: url, config: config, tokens: tokens, set_clock: set_clock} = context

    ingest(
      url,
      tokens,
      Enum.map(1..200, &"row #{&1} #{Base.encode64(:crypto.strong_rand_bytes(300))}")
    )

    set_clock.(~U[2026-12-11 00:00:30.000000Z])
    Maintenance.run_now(:ship)
    assert :ok = Collector.Writer.release(config, "shop", @day, "k1")

    # Damage a page in the middle of the closed file.
    path = local_path(config)
    <<head::binary-size(20_000), byte, tail::binary>> = File.read!(path)
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 0xFF), tail::binary>>)

    log =
      capture_log(fn ->
        assert %{@file_id => {:error, :corrupt}} = Maintenance.run_now(:archive)
      end)

    assert log =~ "archive of shop/2026-12-10.k1 failed (corrupt)"
    assert stored(config, "archive/") == []
    refute Archiver.archived?(path)
  end

  test "after a key change, the file under the old key is archived the same day", context do
    %{url: url, config: config, tokens: tokens, masters: masters} = context
    ingest(url, tokens, "under k1")
    stop_collector()

    rotated = %{config | keys: Keys.new(Map.put(masters, "k2", random_key()), "k2")}
    url = start_collector(rotated)
    ingest(url, tokens, "under k2")

    assert Maintenance.run_now(:archive) == %{@file_id => :ok}
    assert [{@archive_key, _path}] = stored(rotated, "archive/")
    refute Archiver.archived?(local_path(rotated, @day, "k2"))
  end

  describe "retention" do
    test "deletes only files that are both old and archived", context do
      %{url: url, config: config, tokens: tokens, set_clock: set_clock} = context

      for {day, clock} <- [
            {~D[2026-12-10], ~U[2026-12-10 12:00:00.000000Z]},
            {~D[2026-12-11], ~U[2026-12-11 12:00:00.000000Z]},
            {~D[2026-12-12], ~U[2026-12-12 12:00:00.000000Z]}
          ] do
        set_clock.(clock)
        ingest(url, tokens, "day #{day}")
      end

      # The 10th and 11th are archived; the 12th is today.
      assert %{} = Maintenance.run_now(:archive)
      assert length(stored(config, "archive/")) == 2

      # Retention is 3 days: on the 14th the 10th is 4 days old, the 11th is 3.
      set_clock.(~U[2026-12-14 08:00:00.000000Z])
      assert Maintenance.run_now(:retention) == [{"shop", ~D[2026-12-10], "k1"}]

      assert db_files(config, "shop") == ["2026-12-11.k1.db", "2026-12-12.k1.db"]

      # Nothing of the deleted day is left behind: no marker, no -wal, no -shm.
      refute config.data_dir
             |> Path.join("shop")
             |> File.ls!()
             |> Enum.any?(&(&1 =~ "2026-12-10"))

      assert File.exists?(Archiver.marker(local_path(config, ~D[2026-12-11])))

      # The archive is untouched.
      assert length(stored(config, "archive/")) == 2
    end

    test "a file deleted by retention is not rebuilt at the next boot", context do
      %{url: url, config: config, tokens: tokens, set_clock: set_clock} = context
      ingest(url, tokens, "old")
      set_clock.(~U[2026-12-11 00:00:30.000000Z])
      Maintenance.run_now(:archive)
      set_clock.(~U[2026-12-20 00:00:00.000000Z])
      assert [_deleted] = Maintenance.run_now(:retention)

      stop_collector()
      start_collector(config)

      assert Recovery.done?()
      assert db_files(config, "shop") == []
    end
  end
end
