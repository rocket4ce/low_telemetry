defmodule LowTelemetry.EncoderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LowTelemetry.{Config, Encoder}

  @golden Path.expand("../../../contract/ingest/client.ndjson", __DIR__)

  # Built once per test process: it holds compiled patterns and a closure.
  defp config do
    with nil <- Process.get(:encoder_test_config) do
      config =
        Config.load!(
          url: "https://logs.example.cl/api/ingest",
          token: "unused",
          host: "shop@10.0.0.3",
          metadata: [:request_id, :client_ip, :user_id]
        )

      Process.put(:encoder_test_config, config)
      config
    end
  end

  @collector_limits %{
    max_inflated_bytes: 32_000_000,
    max_lines: 5_000,
    max_msg_bytes: 32_768,
    max_meta_bytes: 16_384
  }

  defp encode(event, config \\ config()),
    do: Encoder.encode(event, config, Encoder.formatter(config))

  defp event(level, msg, meta \\ %{}),
    do: %{level: level, msg: msg, meta: Map.merge(%{time: 1_765_382_400_000_001}, meta)}

  # What an app really logs, one of each kind.
  defp samples do
    [
      event(:info, {:string, "GET /users"}, %{
        request_id: "F_x1AbCdEf",
        mfa: {ShopWeb.Endpoint, :call, 2},
        line: 12,
        client_ip: {10, 0, 0, 7}
      }),
      event(:debug, {:string, ["QUERY OK source=", "\"users\"", " db=0.4ms"]}),
      event(:error, {:string, "login failed for juan@example.cl rut 12.345.678-9"}, %{
        request_id: "F_x2"
      }),
      event(:warning, {~c"~s took ~B ms", ["report", 5120]}),
      event(:notice, {:report, %{action: :sync}}),
      event(:error, {:string, "payment declined"}, %{
        user_id: 42,
        client_ip: "190.20.30.40",
        crash_reason: {%RuntimeError{message: "gateway said password=hunter2"}, []}
      }),
      event(:critical, {:string, <<"bytes that are not text: ", 0xFF, 0xFE>>}),
      event(:alert, {:string, "señal débil — reintentando ✓"}),
      event(:emergency, {:string, ""}),
      # Metadata that is not on the allow-list never leaves.
      event(:info, {:string, "signed in"}, %{
        user_token: "tok_live_abc",
        session: %{secret: "s3"},
        pid: self()
      })
    ]
  end

  describe "the contract" do
    # Rendered by Elixir's own formatter, so it is pinned to the main version.
    @tag :golden
    test "what the client sends is exactly the reference file" do
      lines = Enum.map_join(samples(), "", &(encode(&1) <> "\n"))

      if System.get_env("LT_UPDATE_GOLDEN"), do: File.write!(@golden, lines)

      assert lines == File.read!(@golden),
             "the client's output changed; if that is intended, run LT_UPDATE_GOLDEN=1 mix test and review the diff"
    end

    test "the collector accepts every line of it" do
      lines = File.read!(@golden)
      count = lines |> String.split("\n", trim: true) |> length()

      assert {:ok, entries, 0} = Collector.Ingest.parse(lines, :identity, @collector_limits)
      assert length(entries) == count
    end
  end

  describe "a line" do
    test "carries the event's own time, level and message" do
      line = JSON.decode!(encode(event(:warning, {:string, "disk at 91%"})))

      assert line == %{
               "ts" => 1_765_382_400_000_001,
               "level" => "warning",
               "msg" => "disk at 91%",
               "host" => "shop@10.0.0.3",
               "source" => "logger"
             }
    end

    test "sends allow-listed metadata and nothing else" do
      meta = %{
        request_id: "r1",
        client_ip: {1, 2, 3, 4},
        user_id: 7,
        user_token: "tok",
        password: "hunter2",
        conn: %{private: "x"}
      }

      line = JSON.decode!(encode(event(:info, {:string, "m"}, meta)))

      assert line["request_id"] == "r1"
      assert line["meta"] == %{"client_ip" => "1.2.3.4", "user_id" => 7}
      refute encode(event(:info, {:string, "m"}, meta)) =~ "hunter2"
      refute encode(event(:info, {:string, "m"}, meta)) =~ "tok"
    end

    test "redacts the message and metadata values" do
      meta = %{
        request_id: "juan@example.cl",
        client_ip: "rut 12.345.678-9",
        crash_reason: {%RuntimeError{message: "card 4111111111111111"}, []}
      }

      encoded =
        encode(
          event(:error, {:string, "user juan@example.cl paid with 4111 1111 1111 1111"}, meta)
        )

      refute encoded =~ "juan@example.cl"
      refute encoded =~ "12.345.678-9"
      refute encoded =~ "4111"
      assert JSON.decode!(encoded)["msg"] == "user [REDACTED:email] paid with [REDACTED:card]"
    end

    test "cuts oversized messages and values" do
      config = %{config() | max_message_bytes: 100}
      long = String.duplicate("ñ", 5_000)
      line = JSON.decode!(encode(event(:info, {:string, long}, %{client_ip: long}), config))

      assert byte_size(line["msg"]) < 200
      assert byte_size(line["meta"]["client_ip"]) < 4_200
      assert String.valid?(line["msg"]) and String.valid?(line["meta"]["client_ip"])
    end

    test "replaces a time that is not a timestamp" do
      for time <- [0, 1, 1_765_382_400, 1_765_382_400_000, -5, :now, nil] do
        line = JSON.decode!(encode(%{level: :info, msg: {:string, "m"}, meta: %{time: time}}))
        assert_in_delta line["ts"], System.os_time(:microsecond), 5_000_000
      end
    end

    test "names where it was logged" do
      line =
        JSON.decode!(
          encode(event(:info, {:string, "m"}, %{mfa: {MyApp.Worker, :run, 1}, line: 88}))
        )

      assert line["meta"] == %{"mfa" => "MyApp.Worker.run/1", "line" => 88}
    end
  end

  describe "properties" do
    property "any event at all becomes one valid line that the collector accepts" do
      check all(
              level <- member_of(~w(debug info notice warning error critical alert emergency)a),
              msg <- message(),
              meta <- metadata(),
              max_runs: 300
            ) do
        encoded = encode(%{level: level, msg: msg, meta: meta})

        refute encoded =~ "\n"
        assert %{"level" => _, "msg" => message, "ts" => _} = JSON.decode!(encoded)
        assert is_binary(message)
        assert {:ok, [_entry], 0} = Collector.Ingest.parse(encoded, :identity, @collector_limits)
      end
    end
  end

  # Any term, kept small: the point is variety of shape, not size.
  defp any, do: scale(term(), &min(&1, 12))

  defp message do
    one_of([
      map(binary(), &{:string, &1}),
      map(string(:printable), &{:string, &1}),
      map(
        list_of(one_of([binary(), integer(0..0x10FFFF), string(:printable)]), max_length: 5),
        &{:string, &1}
      ),
      map(any(), &{:report, &1}),
      map(list_of(tuple({atom(:alphanumeric), any()}), max_length: 4), &{:report, Map.new(&1)}),
      map(list_of(tuple({atom(:alphanumeric), any()}), max_length: 4), &{:report, &1}),
      map(list_of(any(), max_length: 3), &{~c"~p ~p", &1}),
      map(any(), &{~c"~s", [&1]}),
      any()
    ])
  end

  defp metadata do
    keys = ~w(request_id client_ip user_id mfa line crash_reason other)a

    gen all(
          time <- one_of([constant(1_765_382_400_000_001), any()]),
          extra <- list_of(tuple({member_of(keys), any()}), max_length: 7)
        ) do
      Map.merge(%{time: time}, Map.new(extra))
    end
  end
end
