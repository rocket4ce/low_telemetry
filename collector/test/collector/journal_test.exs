defmodule Collector.JournalTest do
  @moduledoc """
  The journal against a lost disk: what was shipped comes back, exactly, and
  nothing that was altered in the store gets in.
  """

  use Collector.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Collector.{Journal, Maintenance, Recovery}

  @moduletag :tmp_dir
  @moduletag :capture_log

  @day ~D[2026-12-10]
  @file_id {"shop", @day, "k1"}

  setup %{tmp_dir: tmp_dir} = context do
    {now_us, set_clock} = fake_clock(~U[2026-12-10 12:00:00.000000Z])
    setup = new_setup(tmp_dir, now_us: now_us)

    {store, set_store_up} = Collector.TestStore.new(setup.config.object_store)
    config = %{setup.config | object_store: store}

    url = if Map.get(context, :start, true), do: start_collector(config)

    Map.merge(setup, %{config: config, url: url, set_clock: set_clock, set_store_up: set_store_up})
  end

  defp ingest(url, tokens, messages, app \\ "shop") do
    assert %{status: 204} =
             post(url, tokens[app], Enum.map_join(List.wrap(messages), "\n", &line/1))
  end

  defp lose_disk(config) do
    stop_collector()
    File.rm_rf!(config.data_dir)
  end

  defp segment_names(config, prefix \\ "journal/shop/2026-12-10.k1/"),
    do: config |> stored(prefix) |> Enum.map(fn {key, _path} -> Path.basename(key) end)

  describe "shipping" do
    test "new rows go to the store as numbered segments", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      ingest(url, tokens, ["one", "two"])
      assert Maintenance.run_now(:ship) == %{@file_id => :ok}

      [[first_last_id]] = rows(config, "shop", @day, "SELECT max(id) FROM logs")
      assert segment_names(config) == ["00000001-#{first_last_id}.seg"]

      # Nothing new, nothing shipped.
      assert Maintenance.run_now(:ship) == %{@file_id => :ok}
      assert length(segment_names(config)) == 1

      ingest(url, tokens, "three")
      Maintenance.run_now(:ship)

      [[second_last_id]] = rows(config, "shop", @day, "SELECT max(id) FROM logs")

      assert segment_names(config) == [
               "00000001-#{first_last_id}.seg",
               "00000002-#{second_last_id}.seg"
             ]

      assert Journal.cursor(config, @file_id) == {:ok, %{seq: 2, last_id: second_last_id}}
    end

    test "each app and file has its own journal", %{url: url, config: config, tokens: tokens} do
      ingest(url, tokens, "core")
      ingest(url, tokens, "bomberos", "backoffice")

      assert Maintenance.run_now(:ship) == %{@file_id => :ok, {"backoffice", @day, "k1"} => :ok}
      assert [_segment] = segment_names(config, "journal/shop/")
      assert [_segment] = segment_names(config, "journal/backoffice/")
    end

    test "nothing readable reaches the store", %{url: url, config: config, tokens: tokens} do
      marker = "MARKER-" <> Base.encode16(:crypto.strong_rand_bytes(12))
      ingest(url, tokens, [marker, String.duplicate(marker, 50)])
      Maintenance.run_now(:ship)

      assert [{_key, path}] = stored(config, "journal/")
      sealed = File.read!(path)

      refute sealed =~ marker
      refute sealed =~ "shop"
      # Not gzip either: encryption comes last.
      refute match?(<<0x1F, 0x8B, _rest::binary>>, binary_part(sealed, 4, byte_size(sealed) - 4))
      assert <<"LTJ1", _rest::binary>> = sealed
    end

    test "a big backlog is cut into several segments", %{url: url, config: config, tokens: tokens} do
      big = fn index -> "#{index}-" <> Base.encode64(:crypto.strong_rand_bytes(20_000)) end
      for batch <- Enum.chunk_every(1..360, 60), do: ingest(url, tokens, Enum.map(batch, big))

      Maintenance.run_now(:ship)

      assert length(segment_names(config)) > 1
      assert {:ok, %{seq: seq}} = Journal.cursor(config, @file_id)
      assert seq == length(segment_names(config))
    end

    test "when the store is down, shipping is retried and no row is skipped", context do
      %{url: url, config: config, tokens: tokens, set_store_up: set_store_up} = context
      ingest(url, tokens, "before")
      Maintenance.run_now(:ship)

      set_store_up.(false)
      ingest(url, tokens, "during the outage")

      log =
        capture_log(fn ->
          assert Maintenance.run_now(:ship) == %{@file_id => {:error, :unavailable}}
        end)

      assert log =~ "journal of shop/2026-12-10.k1 failed (unavailable); will retry"
      refute log =~ "during the outage"

      set_store_up.(true)
      ingest(url, tokens, "after")
      assert Maintenance.run_now(:ship) == %{@file_id => :ok}

      expected = all_rows(config, "shop", @day)
      lose_disk(config)
      start_collector(config)

      assert all_rows(config, "shop", @day) == expected
      assert Enum.map(expected, &Enum.at(&1, 7)) == ["before", "during the outage", "after"]
    end
  end

  describe "after the disk is lost" do
    test "the collector rebuilds its files at boot, row for row", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      post(url, tokens["shop"], contract("valid.ndjson"))
      Maintenance.run_now(:ship)
      ingest(url, tokens, ["second batch", "with a search term: zanahoria"])
      ingest(url, tokens, "bomberos line", "backoffice")
      Maintenance.run_now(:ship)

      core = all_rows(config, "shop", @day)
      bomberos = all_rows(config, "backoffice", @day)
      assert length(core) == 10

      lose_disk(config)
      log = capture_log(fn -> start_collector(config) end)

      assert log =~ "recovery: rebuilt shop/2026-12-10.k1 from its journal (10 rows)"
      assert Recovery.done?()
      assert all_rows(config, "shop", @day) == core
      assert all_rows(config, "backoffice", @day) == bomberos

      # The rebuilt file is searchable like the original.
      assert [["with a search term: zanahoria"]] =
               rows(
                 config,
                 "shop",
                 @day,
                 "SELECT logs.message FROM logs JOIN logs_fts ON logs_fts.rowid = logs.id WHERE logs_fts MATCH 'zanahoria'"
               )
    end

    test "rows that were not shipped yet are the only ones lost", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      ingest(url, tokens, "shipped")
      Maintenance.run_now(:ship)
      ingest(url, tokens, "written but not shipped")

      lose_disk(config)
      start_collector(config)

      assert [["shipped"]] = rows(config, "shop", @day, "SELECT message FROM logs")
    end

    test "the journal carries on where it was", %{url: url, config: config, tokens: tokens} do
      ingest(url, tokens, "before the loss")
      Maintenance.run_now(:ship)

      lose_disk(config)
      url = start_collector(config)
      ingest(url, tokens, "after the loss")
      assert Maintenance.run_now(:ship) == %{@file_id => :ok}
      assert length(segment_names(config)) == 2

      expected = all_rows(config, "shop", @day)
      assert Enum.map(expected, &Enum.at(&1, 7)) == ["before the loss", "after the loss"]

      # And a second loss brings back both.
      lose_disk(config)
      start_collector(config)
      assert all_rows(config, "shop", @day) == expected
    end

    test "with the store down at boot, logs are accepted and the rebuild happens later",
         context do
      %{
        url: url,
        config: config,
        tokens: tokens,
        set_store_up: set_store_up,
        set_clock: set_clock
      } = context

      ingest(url, tokens, ["old 1", "old 2"])
      Maintenance.run_now(:ship)
      old = all_rows(config, "shop", @day)

      lose_disk(config)
      set_store_up.(false)
      set_clock.(~U[2026-12-10 12:05:00.000000Z])

      log = capture_log(fn -> send(self(), {:url, start_collector(config)}) end)
      assert_received {:url, url}
      assert log =~ "recovery: the object store is unreachable; will retry"
      refute Recovery.done?()

      # A new file is started in place of the lost one.
      ingest(url, tokens, "new 1")
      assert [["new 1"]] = rows(config, "shop", @day, "SELECT message FROM logs")

      set_store_up.(true)

      capture_log(fn ->
        send(Recovery, :retry)
        assert Recovery.done?()
      end)

      merged = all_rows(config, "shop", @day)
      assert Enum.map(merged, &Enum.at(&1, 7)) == ["old 1", "old 2", "new 1"]
      assert Enum.take(merged, 2) == old

      # The new row is shipped after the old ones, without sending those again.
      assert Maintenance.run_now(:ship) == %{@file_id => :ok}
      assert length(segment_names(config)) == 2

      lose_disk(config)
      start_collector(config)
      assert all_rows(config, "shop", @day) == merged
    end

    test "rebuilding twice changes nothing", %{url: url, config: config, tokens: tokens} do
      ingest(url, tokens, ["a", "b", "c"])
      Maintenance.run_now(:ship)
      expected = all_rows(config, "shop", @day)

      stop_collector()
      assert Journal.restore(config, @file_id) == {:ok, 0}
      assert all_rows(config, "shop", @day) == expected

      File.rm_rf!(config.data_dir)
      assert Journal.restore(config, @file_id) == {:ok, 3}
      assert Journal.restore(config, @file_id) == {:ok, 0}
      assert all_rows(config, "shop", @day) == expected
    end

    test "a file whose key is gone is reported, not silently skipped", context do
      %{url: url, config: config, tokens: tokens} = context
      ingest(url, tokens, "under k1")
      Maintenance.run_now(:ship)
      lose_disk(config)

      without_k1 = %{config | keys: Keys.new(%{"k2" => random_key()}, "k2")}
      log = capture_log(fn -> start_collector(without_k1) end)

      assert log =~ "recovery: shop/2026-12-10.k1 needs key k1, which is not in LT_KEYS"
      assert db_files(config, "shop") == []
    end
  end

  describe "a journal that was tampered with" do
    setup %{url: url, config: config, tokens: tokens} do
      ingest(url, tokens, ["first"])
      Maintenance.run_now(:ship)
      ingest(url, tokens, ["second"])
      Maintenance.run_now(:ship)
      ingest(url, tokens, ["third"])
      Maintenance.run_now(:ship)
      ingest(url, tokens, "other app", "backoffice")
      Maintenance.run_now(:ship)

      lose_disk(config)
      [one, two, three] = stored(config, "journal/shop/")
      [other] = stored(config, "journal/backoffice/")
      %{one: one, two: two, three: three, other: other}
    end

    defp assert_refused(config, reason) do
      assert Journal.restore(config, @file_id) == {:error, reason}
      # All or nothing: no row of a bad journal is kept.
      assert db_files(config, "shop") == [] or
               rows(config, "shop", @day, "SELECT count(*) FROM logs") == [[0]]
    end

    test "is restored when intact", %{config: config} do
      assert Journal.restore(config, @file_id) == {:ok, 3}
    end

    test "a changed byte anywhere is refused", %{config: config, two: {_key, path}} do
      original = File.read!(path)

      for position <- [0, 4, 15, 16, 31, 40, byte_size(original) - 1] do
        <<head::binary-size(position), byte, tail::binary>> = original
        File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)

        reason = if position < 4, do: :bad_segment, else: :tampered
        assert_refused(config, reason)
      end
    end

    test "a truncated or emptied segment is refused", %{config: config, two: {_key, path}} do
      original = File.read!(path)

      File.write!(path, binary_part(original, 0, byte_size(original) - 5))
      assert_refused(config, :tampered)

      File.write!(path, "")
      assert_refused(config, :bad_segment)
    end

    test "segments cannot be swapped", %{config: config, one: {_, first}, two: {_, second}} do
      {a, b} = {File.read!(first), File.read!(second)}
      File.write!(first, b)
      File.write!(second, a)

      assert_refused(config, :tampered)
    end

    test "a segment cannot be replayed under another name", %{
      config: config,
      two: {_, second},
      three: {_, third}
    } do
      File.cp!(
        second,
        String.replace(third, "00000003-", "00000004-")
        |> String.replace(~r/-\d+\.seg$/, "-9999999999999999.seg")
      )

      assert_refused(config, :tampered)
    end

    test "a segment of another app is refused", %{
      config: config,
      two: {_, second},
      other: {_, other}
    } do
      File.cp!(other, second)

      assert_refused(config, :tampered)
    end

    test "a missing segment is noticed", %{config: config, one: {_, first}, two: {_, second}} do
      File.rm!(second)
      assert_refused(config, :journal_gap)

      File.rm!(first)
      assert_refused(config, :journal_gap)
    end

    test "a foreign object in the journal is noticed", %{config: config, one: {_, first}} do
      File.write!(Path.join(Path.dirname(first), "notes.txt"), "hello")

      assert_refused(config, :journal_gap)
    end

    test "another keyring cannot read it", %{config: config} do
      stranger = %{config | keys: Keys.new(%{"k1" => random_key()}, "k1")}

      assert Journal.restore(stranger, @file_id) == {:error, :tampered}
    end

    test "the collector still boots and says what it could not rebuild", %{
      config: config,
      two: {_, second}
    } do
      File.write!(second, "garbage")
      log = capture_log(fn -> send(self(), {:url, start_collector(config)}) end)
      assert_received {:url, url}

      assert log =~ "recovery: could not rebuild shop/2026-12-10.k1 (bad_segment)"
      assert log =~ "recovery: rebuilt backoffice/2026-12-10.k1"
      assert %{status: 200} = Req.get!(url <> "/healthz", retry: false)
    end
  end

  describe "a file that could not be rebuilt" do
    setup %{url: url, config: config, tokens: tokens} = context do
      ingest(url, tokens, ["first"])
      Maintenance.run_now(:ship)
      ingest(url, tokens, ["second"])
      Maintenance.run_now(:ship)
      ingest(url, tokens, "other app", "backoffice")
      Maintenance.run_now(:ship)

      lose_disk(config)
      [_one, {_key, damaged}] = stored(config, "journal/shop/")
      intact = File.read!(damaged)
      File.write!(damaged, "garbage")
      # Time goes on: ids come from the clock, and a new file must not reuse
      # those of the lost one.
      context.set_clock.(~U[2026-12-10 12:05:00.000000Z])
      %{damaged: damaged, intact: intact}
    end

    test "is not archived as if it were the whole day, and is rebuilt once its journal is back",
         context do
      %{config: config, tokens: tokens, set_clock: set_clock} = context
      url = start_collector(config)
      assert Recovery.pending?(config, @file_id)
      refute Recovery.pending?(config, {"backoffice", @day, "k1"})

      # The app keeps logging into a file that lacks the day's earlier rows.
      ingest(url, tokens, ["after the loss"])
      assert Maintenance.run_now(:ship) |> Map.fetch!(@file_id) == :ok

      set_clock.(~U[2026-12-11 00:01:00.000000Z])

      assert Maintenance.run_now(:archive) == %{
               @file_id => {:error, :recovering},
               {"backoffice", @day, "k1"} => :ok
             }

      assert stored(config, "archive/shop/") == []

      # Someone puts the damaged segment back; the next boot finishes the job.
      File.write!(context.damaged, context.intact)
      stop_collector()
      start_collector(config)

      refute Recovery.pending?(config, @file_id)

      assert rows(config, "shop", @day, "SELECT message FROM logs ORDER BY id") ==
               [["first"], ["second"], ["after the loss"]]

      assert Maintenance.run_now(:archive) == %{@file_id => :ok}
    end

    test "is archived with what it has once its journal no longer exists", context do
      %{config: config, tokens: tokens, set_clock: set_clock} = context
      url = start_collector(config)
      ingest(url, tokens, ["after the loss"])
      stop_collector()

      # The store keeps journals for a few days only.
      for {_key, path} <- stored(config, "journal/shop/"), do: File.rm!(path)

      log = capture_log(fn -> start_collector(config) end)
      assert log =~ "the journal of shop/2026-12-10.k1 is gone from the store"
      refute Recovery.pending?(config, @file_id)

      set_clock.(~U[2026-12-11 00:01:00.000000Z])
      assert %{@file_id => :ok} = Maintenance.run_now(:archive)
    end

    test "nothing is archived while it is not known what is missing", context do
      %{config: config, set_store_up: set_store_up, set_clock: set_clock} = context
      File.write!(context.damaged, context.intact)
      set_store_up.(false)
      url = start_collector(config)
      refute Recovery.done?()

      ingest(url, context.tokens, ["after the loss"])
      set_clock.(~U[2026-12-11 00:01:00.000000Z])
      set_store_up.(true)

      # The store is back, but the rebuild has not been tried again yet.
      assert Maintenance.run_now(:archive) == %{@file_id => {:error, :recovering}}

      send(Recovery, :retry)
      assert Recovery.done?()

      assert rows(config, "shop", @day, "SELECT message FROM logs ORDER BY id") ==
               [["first"], ["second"], ["after the loss"]]

      assert %{@file_id => :ok} = Maintenance.run_now(:archive)
    end
  end

  describe "segments" do
    @describetag start: false

    property "open what was sealed, and only that", %{config: config} do
      {:ok, key} = Keys.journal_key(config.keys, "k1", "shop", @day)

      check all(
              rows <- list_of(row(), min_length: 1, max_length: 20),
              seq <- integer(1..10_000),
              last_id <- integer(1..1_000_000_000)
            ) do
        sealed = Journal.seal(key, @file_id, seq, last_id, rows)

        assert Journal.open(key, @file_id, seq, last_id, sealed) == {:ok, rows}
        assert Journal.open(key, @file_id, seq + 1, last_id, sealed) == {:error, :tampered}
        assert Journal.open(key, @file_id, seq, last_id + 1, sealed) == {:error, :tampered}

        assert Journal.open(key, {"backoffice", @day, "k1"}, seq, last_id, sealed) ==
                 {:error, :tampered}

        assert Journal.open(key, {"shop", Date.add(@day, 1), "k1"}, seq, last_id, sealed) ==
                 {:error, :tampered}
      end
    end

    property "any flipped bit is detected", %{config: config} do
      {:ok, key} = Keys.journal_key(config.keys, "k1", "shop", @day)

      sealed =
        Journal.seal(key, @file_id, 1, 9, [[9, 1, 1, "info", nil, "logger", nil, "message", nil]])

      check all(position <- integer(0..(byte_size(sealed) - 1)), bit <- integer(0..7)) do
        <<head::binary-size(position), byte, tail::binary>> = sealed
        altered = <<head::binary, Bitwise.bxor(byte, Bitwise.bsl(1, bit)), tail::binary>>

        assert {:error, reason} = Journal.open(key, @file_id, 1, 9, altered)
        assert reason in [:tampered, :bad_segment]
      end
    end

    test "two seals of the same rows differ", %{config: config} do
      {:ok, key} = Keys.journal_key(config.keys, "k1", "shop", @day)
      rows = [[9, 1, 1, "info", nil, "logger", nil, "message", nil]]

      refute Journal.seal(key, @file_id, 1, 9, rows) == Journal.seal(key, @file_id, 1, 9, rows)
    end

    defp row do
      gen all(
            id <- positive_integer(),
            message <- string(:printable, max_length: 100),
            request_id <- one_of([constant(nil), string(:alphanumeric, max_length: 12)])
          ) do
        [
          id,
          1_765_382_400_000_001,
          1_765_382_400_000_002,
          "info",
          nil,
          "logger",
          request_id,
          message,
          nil
        ]
      end
    end
  end
end
