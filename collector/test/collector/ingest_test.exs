defmodule Collector.IngestTest do
  use Collector.Case, async: true
  use ExUnitProperties

  alias Collector.{Entry, Ingest}

  @limits %Config{
            data_dir: "/unused",
            ip: {127, 0, 0, 1},
            port: 0,
            keys: nil,
            tokens: [],
            object_store: nil,
            retention_days: 1,
            journal_interval_ms: 1
          }.limits

  describe "the contract fixtures" do
    test "every valid line is accepted, in order" do
      lines = contract_lines("valid.ndjson")

      assert {:ok, entries, 0} = Ingest.parse(contract("valid.ndjson"), :identity, @limits)
      assert length(entries) == length(lines)
      assert Enum.map(entries, & &1.level) == Entry.levels()
      assert Enum.map(entries, & &1.ts) == Enum.map(lines, &JSON.decode!(&1)["ts"])
    end

    test "every invalid line is rejected on its own" do
      for line <- contract_lines("invalid.ndjson") do
        assert {:ok, [], 1} == Ingest.parse(line, :identity, @limits), "accepted: #{line}"
      end
    end

    test "valid lines survive next to invalid ones" do
      body = contract("invalid.ndjson") <> contract("valid.ndjson")
      rejected = length(contract_lines("invalid.ndjson"))

      assert {:ok, entries, ^rejected} = Ingest.parse(body, :identity, @limits)
      assert length(entries) == length(contract_lines("valid.ndjson"))
    end

    test "gzip gives the same result as plain" do
      body = contract("valid.ndjson")

      assert Ingest.parse(:zlib.gzip(body), :gzip, @limits) ==
               Ingest.parse(body, :identity, @limits)
    end
  end

  describe "normalization" do
    test "defaults source and keeps optional fields" do
      {:ok, [minimal, full | _rest], 0} =
        Ingest.parse(contract("valid.ndjson"), :identity, @limits)

      assert %Entry{source: "logger", host: nil, request_id: nil, meta: nil} = minimal
      assert %Entry{host: "shop@10.0.0.3", request_id: "F_x1AbCdEf"} = full

      assert JSON.decode!(full.meta) == %{
               "module" => "ShopWeb.UserController",
               "line" => 42,
               "client_ip" => "1.2.3.4"
             }
    end

    test "cuts a long message without splitting a character" do
      limits = %{@limits | max_msg_bytes: 10}
      line = JSON.encode!(%{ts: 1_765_382_400_000_001, level: "info", msg: "aaaaaaaaañ and more"})

      assert {:ok, [%Entry{message: message}], 0} = Ingest.parse(line, :identity, limits)
      assert message == "aaaaaaaaa…[truncated]"
      assert String.valid?(message)
    end

    test "replaces oversized meta instead of dropping the line" do
      limits = %{@limits | max_meta_bytes: 20}

      line =
        JSON.encode!(%{
          ts: 1_765_382_400_000_001,
          level: "info",
          msg: "m",
          meta: %{k: String.duplicate("x", 50)}
        })

      assert {:ok, [%Entry{meta: ~s({"_truncated":true})}], 0} =
               Ingest.parse(line, :identity, limits)
    end

    test "blank lines and CRLF are fine" do
      [first, second | _rest] = contract_lines("valid.ndjson")

      assert {:ok, [_one, _two], 0} =
               Ingest.parse("\n#{first}\r\n\r\n#{second}\n\n", :identity, @limits)
    end
  end

  describe "limits" do
    test "a gzip that inflates past the limit is refused without inflating it all" do
      limits = %{@limits | max_inflated_bytes: 1_000_000}
      bomb = :zlib.gzip(:binary.copy("a", 200_000_000))

      assert byte_size(bomb) < 250_000
      assert Ingest.parse(bomb, :gzip, limits) == {:error, :too_large}
    end

    test "a plain body past the limit is refused" do
      limits = %{@limits | max_inflated_bytes: 10}
      assert Ingest.parse(String.duplicate("a", 11), :identity, limits) == {:error, :too_large}
    end

    test "too many lines are refused" do
      limits = %{@limits | max_lines: 3}
      [line | _rest] = contract_lines("valid.ndjson")

      assert {:ok, [_, _, _], 0} =
               Ingest.parse(String.duplicate(line <> "\n", 3), :identity, limits)

      assert Ingest.parse(String.duplicate(line <> "\n", 4), :identity, limits) ==
               {:error, :too_many_lines}
    end

    test "data that is not gzip, or is cut short, is refused" do
      whole = :zlib.gzip(contract("valid.ndjson"))

      assert Ingest.parse("plain text", :gzip, @limits) == {:error, :bad_gzip}

      assert Ingest.parse(binary_part(whole, 0, byte_size(whole) - 9), :gzip, @limits) ==
               {:error, :bad_gzip}

      assert Ingest.parse(<<>>, :gzip, @limits) == {:error, :bad_gzip}
    end
  end

  describe "properties" do
    property "no body makes the parser raise" do
      check all(body <- binary(), encoding <- member_of([:identity, :gzip])) do
        assert match?({:ok, _entries, _rejected}, Ingest.parse(body, encoding, @limits)) or
                 match?({:error, _reason}, Ingest.parse(body, encoding, @limits))
      end
    end

    property "arbitrary JSON lines are either entries or rejections, never a crash" do
      check all(values <- list_of(json_value(), max_length: 20)) do
        body = Enum.map_join(values, "\n", &JSON.encode!/1)

        assert {:ok, entries, rejected} = Ingest.parse(body, :identity, @limits)
        assert length(entries) + rejected == length(values)
        assert Enum.all?(entries, &match?(%Entry{}, &1))
      end
    end

    property "every line that follows the contract is accepted and kept as sent" do
      check all(event <- contract_event()) do
        assert {:ok, [entry], 0} = Ingest.parse(JSON.encode!(event), :identity, @limits)
        assert entry.ts == event["ts"]
        assert Atom.to_string(entry.level) == event["level"]
        assert entry.message == event["msg"]
        assert entry.request_id == event["request_id"]
        assert (entry.meta && JSON.decode!(entry.meta)) == event["meta"]
      end
    end
  end

  # Any JSON value, with maps that often look like events of the contract.
  defp json_value do
    scalar =
      one_of([constant(nil), boolean(), integer(), float(), string(:printable, max_length: 20)])

    keys = ~w(ts level msg host source request_id meta other)

    tree(scalar, fn child ->
      one_of([
        list_of(child, max_length: 4),
        map(list_of(tuple({member_of(keys), child}), max_length: 6), &Map.new/1)
      ])
    end)
  end

  defp contract_event do
    gen all(
          ts <- integer(946_684_800_000_000..4_102_444_799_999_999),
          level <- member_of(Enum.map(Entry.levels(), &Atom.to_string/1)),
          msg <- string(:printable, max_length: 200),
          request_id <-
            one_of([constant(nil), string(:alphanumeric, min_length: 1, max_length: 30)]),
          meta <-
            one_of([
              constant(nil),
              map_of(
                string(:alphanumeric, min_length: 1, max_length: 8),
                one_of([integer(), string(:printable, max_length: 20), boolean()]),
                max_length: 5
              )
            ])
        ) do
      %{"ts" => ts, "level" => level, "msg" => msg, "request_id" => request_id, "meta" => meta}
    end
  end
end
