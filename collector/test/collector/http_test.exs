defmodule Collector.HttpTest do
  @moduledoc """
  The collector end to end: a real HTTP server writing real encrypted files.
  """

  use Collector.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  @noon ~U[2026-12-10 12:00:00.000000Z]

  setup %{tmp_dir: tmp_dir} = context do
    {now_us, set_clock} = fake_clock(@noon)
    setup = new_setup(tmp_dir, [now_us: now_us] ++ Map.get(context, :config, []))

    Map.merge(setup, %{url: start_collector(setup.config), set_clock: set_clock})
  end

  describe "POST /api/ingest" do
    test "stores every line of the contract", %{url: url, config: config, tokens: tokens} do
      assert %{status: 204, body: ""} = post(url, tokens["shop"], contract("valid.ndjson"))

      sent = Enum.map(contract_lines("valid.ndjson"), &JSON.decode!/1)

      stored =
        rows(
          config,
          "shop",
          ~D[2026-12-10],
          "SELECT ts, level, message, host, source, request_id, meta, received_at FROM logs ORDER BY id"
        )

      assert length(stored) == length(sent)

      for {event, [ts, level, message, host, source, request_id, meta, received_at]} <-
            Enum.zip(sent, stored) do
        assert ts == event["ts"]
        assert level == event["level"]
        assert message == event["msg"]
        assert host == event["host"]
        assert source == (event["source"] || "logger")
        assert request_id == event["request_id"]
        assert (meta && JSON.decode!(meta)) == event["meta"]
        assert received_at == DateTime.to_unix(@noon, :microsecond)
      end
    end

    test "takes what the client library sends", %{url: url, config: config, tokens: tokens} do
      # The client's encoder writes this file from its own tests.
      sent = contract_lines("client.ndjson")
      assert %{status: 204, body: ""} = post(url, tokens["shop"], contract("client.ndjson"))

      stored = rows(config, "shop", ~D[2026-12-10], "SELECT message FROM logs ORDER BY id")
      assert List.flatten(stored) == Enum.map(sent, &JSON.decode!(&1)["msg"])
    end

    test "what was stored can be searched", %{url: url, config: config, tokens: tokens} do
      post(url, tokens["shop"], contract("valid.ndjson"))

      assert [[1_765_382_400_000_005]] =
               rows(
                 config,
                 "shop",
                 ~D[2026-12-10],
                 "SELECT logs.ts FROM logs JOIN logs_fts ON logs_fts.rowid = logs.id WHERE logs_fts MATCH 'timeout' AND level = 'error'"
               )

      assert [[1_765_382_400_000_002], [1_765_382_400_000_005]] =
               rows(
                 config,
                 "shop",
                 ~D[2026-12-10],
                 "SELECT ts FROM logs WHERE request_id = ?1 ORDER BY id",
                 ["F_x1AbCdEf"]
               )

      assert [["1.2.3.4"]] =
               rows(
                 config,
                 "shop",
                 ~D[2026-12-10],
                 "SELECT meta ->> 'client_ip' FROM logs WHERE request_id IS NOT NULL ORDER BY id LIMIT 1"
               )
    end

    test "takes plain bodies too", %{url: url, config: config, tokens: tokens} do
      assert %{status: 204} = post(url, tokens["shop"], contract("valid.ndjson"), gzip: false)
      assert [[8]] = rows(config, "shop", ~D[2026-12-10], "SELECT count(*) FROM logs")
    end

    test "appends across requests", %{url: url, config: config, tokens: tokens} do
      for _ <- 1..3,
          do: assert(%{status: 204} = post(url, tokens["shop"], contract("valid.ndjson")))

      assert [[24, 24]] =
               rows(
                 config,
                 "shop",
                 ~D[2026-12-10],
                 "SELECT count(*), count(DISTINCT id) FROM logs"
               )
    end

    test "an empty body is fine and writes nothing", %{url: url, config: config, tokens: tokens} do
      assert %{status: 204} = post(url, tokens["shop"], "")
      assert db_files(config, "shop") == []
    end

    test "each token writes only to its own app", %{url: url, config: config, tokens: tokens} do
      [core_line, bomberos_line | _rest] = contract_lines("valid.ndjson")

      assert %{status: 204} = post(url, tokens["shop"], core_line)
      assert %{status: 204} = post(url, tokens["backoffice"], bomberos_line)

      assert [["minimal line"]] =
               rows(config, "shop", ~D[2026-12-10], "SELECT message FROM logs")

      assert [["GET /users"]] =
               rows(config, "backoffice", ~D[2026-12-10], "SELECT message FROM logs")
    end

    test "keeps the valid lines and reports the rest", %{url: url, config: config, tokens: tokens} do
      body = contract("invalid.ndjson") <> contract("valid.ndjson")
      rejected = length(contract_lines("invalid.ndjson"))

      assert %{status: 200, body: body} = post(url, tokens["shop"], body)
      assert JSON.decode!(body) == %{"accepted" => 8, "rejected" => rejected}
      assert [[8]] = rows(config, "shop", ~D[2026-12-10], "SELECT count(*) FROM logs")
    end

    test "a body with no valid line is a client error", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      rejected = length(contract_lines("invalid.ndjson"))

      assert %{status: 400, body: body} =
               post(url, tokens["shop"], contract("invalid.ndjson"))

      assert JSON.decode!(body) == %{"accepted" => 0, "rejected" => rejected}
      assert db_files(config, "shop") == []
    end
  end

  describe "authentication" do
    test "refuses requests without a known token", %{url: url, config: config, tokens: tokens} do
      known = tokens["shop"]
      hash_hex = Base.encode16(:crypto.hash(:sha256, known), case: :lower)

      for token <- [nil, "", "nope", known <> "x", String.slice(known, 0..-2//1), hash_hex] do
        assert %{status: 401, body: ""} = post(url, token, contract("valid.ndjson"))
      end

      for header <- ["Basic " <> known, "bearer " <> known, known] do
        assert %{status: 401} =
                 post(url, nil, contract("valid.ndjson"), headers: [{"authorization", header}])
      end

      assert db_files(config, "shop") == []
      assert db_files(config, "backoffice") == []
    end

    test "the app cannot be chosen by the request", %{url: url, config: config, tokens: tokens} do
      response =
        Req.post!(url <> "/api/ingest?app=backoffice",
          body: contract("valid.ndjson"),
          headers: [{"authorization", "Bearer " <> tokens["shop"]}, {"x-app", "backoffice"}],
          retry: false
        )

      assert response.status == 204
      assert db_files(config, "backoffice") == []
      assert db_files(config, "shop") == ["2026-12-10.k1.db"]
    end
  end

  describe "limits" do
    @tag config: [
           limits: %{
             max_body_bytes: 2_000,
             max_inflated_bytes: 50_000,
             max_lines: 20,
             max_msg_bytes: 32_768,
             max_meta_bytes: 16_384
           }
         ]
    test "oversized requests are refused and write nothing", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      [line | _rest] = contract_lines("valid.ndjson")
      token = tokens["shop"]

      # Too big on the wire.
      assert %{status: 413} = post(url, token, :crypto.strong_rand_bytes(3_000), gzip: false)
      # Small on the wire, huge once inflated.
      assert %{status: 413} = post(url, token, :binary.copy("a", 5_000_000))
      # Too many lines.
      assert %{status: 413} = post(url, token, String.duplicate(line <> "\n", 21))

      assert db_files(config, "shop") == []
      assert %{status: 204} = post(url, token, String.duplicate(line <> "\n", 20))
    end

    test "broken or unknown encodings are refused", %{url: url, tokens: tokens} do
      token = tokens["shop"]

      assert %{status: 400} =
               post(url, token, "not gzip", gzip: false, headers: [{"content-encoding", "gzip"}])

      assert %{status: 415} =
               post(url, token, "x", gzip: false, headers: [{"content-encoding", "br"}])
    end
  end

  describe "other routes" do
    test "health check and unknown paths", %{url: url, tokens: tokens} do
      assert %{status: 200, body: "ok"} = Req.get!(url <> "/healthz", retry: false)
      assert %{status: 404} = Req.get!(url <> "/", retry: false)
      assert %{status: 404} = Req.get!(url <> "/api/ingest", retry: false)

      assert %{status: 404} =
               Req.get!(url <> "/data/shop/2026-12-10.k1.db",
                 headers: [{"authorization", "Bearer " <> tokens["shop"]}],
                 retry: false
               )
    end
  end

  describe "files" do
    test "are encrypted while being written", %{url: url, config: config, tokens: tokens} do
      marker = "MARKER-" <> Base.encode16(:crypto.strong_rand_bytes(12))

      line =
        JSON.encode!(%{
          ts: 1_765_382_400_000_001,
          level: "error",
          msg: marker,
          request_id: marker,
          meta: %{note: marker}
        })

      assert %{status: 204} = post(url, tokens["shop"], line)

      directory = Path.join(config.data_dir, "shop")
      files = File.ls!(directory)

      assert "2026-12-10.k1.db" in files

      for file <- files do
        contents = File.read!(Path.join(directory, file))
        refute contents =~ marker, "#{file} holds the log line in the clear"
        refute String.starts_with?(contents, "SQLite format 3")
      end

      assert [[^marker]] = rows(config, "shop", ~D[2026-12-10], "SELECT message FROM logs")
    end

    test "a new file starts when the UTC day changes", %{
      url: url,
      config: config,
      tokens: tokens,
      set_clock: set_clock
    } do
      [before_midnight, after_midnight | _rest] = contract_lines("valid.ndjson")

      set_clock.(~U[2026-12-10 23:59:59.900000Z])
      assert %{status: 204} = post(url, tokens["shop"], before_midnight)

      set_clock.(~U[2026-12-11 00:00:00.100000Z])
      assert %{status: 204} = post(url, tokens["shop"], after_midnight)

      assert db_files(config, "shop") == ["2026-12-10.k1.db", "2026-12-11.k1.db"]

      # The finished day is a single closed file, ready to be archived.
      closed = LogFile.path(config.data_dir, "shop", ~D[2026-12-10], "k1")
      refute File.exists?(closed <> "-wal")
      refute File.exists?(closed <> "-shm")

      assert [["minimal line"]] =
               rows(config, "shop", ~D[2026-12-10], "SELECT message FROM logs")

      assert [["GET /users"]] =
               rows(config, "shop", ~D[2026-12-11], "SELECT message FROM logs")
    end

    test "the file is chosen by arrival time, not by the event's own time", %{
      url: url,
      config: config,
      tokens: tokens
    } do
      late =
        JSON.encode!(%{
          ts: DateTime.to_unix(~U[2026-12-08 10:00:00Z], :microsecond),
          level: "info",
          msg: "sent two days late"
        })

      assert %{status: 204} = post(url, tokens["shop"], late)
      assert db_files(config, "shop") == ["2026-12-10.k1.db"]
    end

    test "a new active key starts a new file and old files stay readable", %{
      url: url,
      config: config,
      tokens: tokens,
      masters: masters
    } do
      [first, second | _rest] = contract_lines("valid.ndjson")
      assert %{status: 204} = post(url, tokens["shop"], first)

      stop_collector()

      rotated = %{config | keys: Keys.new(Map.put(masters, "k2", random_key()), "k2")}
      url = start_collector(rotated)
      assert %{status: 204} = post(url, tokens["shop"], second)

      assert db_files(rotated, "shop") == ["2026-12-10.k1.db", "2026-12-10.k2.db"]

      assert [["minimal line"]] =
               rows(rotated, "shop", ~D[2026-12-10], "SELECT message FROM logs", [], "k1")

      assert [["GET /users"]] =
               rows(rotated, "shop", ~D[2026-12-10], "SELECT message FROM logs", [], "k2")

      # The old keyring cannot read what the new key wrote.
      assert LogFile.open(
               config.data_dir,
               config.keys,
               "shop",
               ~D[2026-12-10],
               "k2",
               :readonly
             ) == {:error, :unknown_kid}
    end

    test "data survives a restart", %{url: url, config: config, tokens: tokens} do
      [first, second | _rest] = contract_lines("valid.ndjson")
      assert %{status: 204} = post(url, tokens["shop"], first)

      stop_collector()
      url = start_collector(config)
      assert %{status: 204} = post(url, tokens["shop"], second)

      assert [["minimal line"], ["GET /users"]] =
               rows(config, "shop", ~D[2026-12-10], "SELECT message FROM logs ORDER BY id")
    end
  end

  describe "secrets and log lines stay out of the collector's own output" do
    test "the config can be printed without revealing a key", %{config: config, masters: masters} do
      {:ok, db_key} = Keys.db_key(config.keys, "k1", "shop", ~D[2026-12-10])
      {:ok, journal_key} = Keys.journal_key(config.keys, "k1", "shop", ~D[2026-12-10])

      printed =
        inspect(config, limit: :infinity, printable_limit: :infinity, structs: false) <>
          IO.iodata_to_binary(:io_lib.format("~p ~w", [config, config]))

      for secret <- [masters["k1"], db_key.(), journal_key.()], rendering <- renderings(secret) do
        refute printed =~ rendering
      end
    end

    test "a failing write, a crashing writer and a killed writer log no data", %{
      url: url,
      config: config,
      tokens: tokens,
      masters: masters
    } do
      marker = "MARKER-" <> Base.encode16(:crypto.strong_rand_bytes(12))
      line = JSON.encode!(%{ts: 1_765_382_400_000_001, level: "error", msg: marker})
      token = tokens["shop"]
      {:ok, db_key} = Keys.db_key(config.keys, "k1", "shop", ~D[2026-12-10])

      log =
        capture_log([level: :debug], fn ->
          assert %{status: 204} = post(url, token, line)
          [{writer, _value}] = Registry.lookup(Collector.WriterRegistry, "shop")

          # 1. The disk refuses the write: a file sits where the app's directory goes.
          File.write!(Path.join(config.data_dir, "backoffice"), "in the way")
          assert %{status: 503} = post(url, tokens["backoffice"], line)

          # 2. The writer fails while holding a request it does not understand.
          reference = Process.monitor(writer)
          assert GenServer.call(writer, {:unknown, marker, token}) == {:error, :unavailable}
          assert_receive {:DOWN, ^reference, :process, ^writer, :crashed}

          # 3. A fresh writer is killed outright.
          assert %{status: 204} = post(url, token, line)
          [{writer, _value}] = Registry.lookup(Collector.WriterRegistry, "shop")
          reference = Process.monitor(writer)
          Process.exit(writer, :kill)
          assert_receive {:DOWN, ^reference, :process, ^writer, :killed}

          # And the collector keeps working.
          assert %{status: 204} = post(url, token, line)
        end)

      assert log =~ "writer backoffice: write failed (cannot_open)"

      assert log =~
               "writer shop crashed: FunctionClauseError at Collector.Writer.handle_request/2"

      refute log =~ "MARKER"
      refute log =~ marker
      refute log =~ token

      for secret <- [masters["k1"], db_key.()], rendering <- renderings(secret) do
        refute log =~ rendering
      end

      assert [[count]] =
               rows(
                 config,
                 "shop",
                 ~D[2026-12-10],
                 "SELECT count(*) FROM logs WHERE message = ?1",
                 [marker]
               )

      assert count >= 3
    end
  end
end
