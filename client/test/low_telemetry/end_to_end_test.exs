defmodule LowTelemetry.EndToEndTest do
  @moduledoc """
  The client against the real collector: what an app logs ends up, redacted,
  in an encrypted file, and logging never waits for the network.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import LowTelemetry.CollectorHelper, only: [eventually: 1, eventually: 2, rows: 2]

  alias LowTelemetry.{Buffer, CollectorHelper, Config}
  alias LowTelemetry.Supervisor, as: Client

  require Logger

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} = context do
    collector = CollectorHelper.start(tmp_dir)

    settings =
      Keyword.merge(
        [
          url: collector.url,
          token: collector.token,
          metadata: [:request_id, :client_ip],
          flush_interval_ms: 50
        ],
        Map.get(context, :client, [])
      )

    unless context[:start_client] == false,
      do: start_supervised!({Client, Config.load!(settings)})

    Map.merge(collector, %{settings: settings, tmp_dir: tmp_dir})
  end

  defp messages(config),
    do: config |> rows("SELECT message FROM logs ORDER BY id") |> List.flatten()

  defp installed_handlers, do: Enum.count(:logger.get_handler_ids(), &(&1 == :low_telemetry))

  # Runs the client the way a host app does: from its application environment.
  defp restart_application(settings) do
    :ok = Application.stop(:low_telemetry_client)
    Application.put_all_env(low_telemetry_client: settings)
    :ok = Application.start(:low_telemetry_client)

    on_exit(fn ->
      Application.stop(:low_telemetry_client)
      for {key, _value} <- settings, do: Application.delete_env(:low_telemetry_client, key)
      :ok = Application.start(:low_telemetry_client)
    end)
  end

  defp kill_sender do
    pid = Process.whereis(Buffer)
    reference = Process.monitor(pid)

    # Inside a capture on purpose: ExUnit swaps handlers around it, which is
    # what the client's own handler has to survive.
    capture_log(fn ->
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^reference, :process, ^pid, :killed}
    end)

    assert eventually(fn -> Process.whereis(Buffer) not in [nil, pid] end)
  end

  test "without configuration the client installs nothing", %{config: _config} = context do
    stop_supervised!(Client)

    assert LowTelemetry.Config.load!(Application.get_all_env(:low_telemetry_client)) == :disabled
    assert {:error, {:not_found, :low_telemetry}} = :logger.get_handler_config(:low_telemetry)
    assert context.settings[:url]
  end

  test "an error reaches the collector, redacted, within two seconds", %{config: config} do
    Logger.error("boom user@x.cl 12.345.678-9",
      request_id: "abc",
      client_ip: {190, 20, 30, 40},
      user_token: "tok_live"
    )

    assert [[level, message, request_id, source, host, meta, ts]] =
             eventually(fn ->
               case rows(
                      config,
                      "SELECT level, message, request_id, source, host, meta, ts FROM logs"
                    ) do
                 [] -> nil
                 rows -> rows
               end
             end)

    assert level == "error"
    assert message == "boom [REDACTED:email] [REDACTED:rut]"
    assert request_id == "abc"
    assert source == "logger"
    assert is_binary(host) and host != ""
    assert_in_delta ts, System.os_time(:microsecond), 5_000_000

    meta = JSON.decode!(meta)
    assert meta["client_ip"] == "190.20.30.40"
    assert meta["mfa"] =~ "LowTelemetry.EndToEndTest"
    assert is_integer(meta["line"])
    refute Map.has_key?(meta, "user_token")
  end

  test "lines arrive in the order they were logged, across batches", %{config: config} do
    for index <- 1..1_200, do: Logger.info("line #{index}")
    assert Buffer.flush() == :ok

    assert messages(config) == Enum.map(1..1_200, &"line #{&1}")
  end

  test "lines logged by many processes at once all arrive, once", %{config: config} do
    1..40
    |> Task.async_stream(
      fn process -> for index <- 1..50, do: Logger.info("p#{process} l#{index}") end,
      max_concurrency: 40
    )
    |> Stream.run()

    assert Buffer.flush() == :ok

    stored = messages(config)
    assert length(stored) == 2_000
    assert length(Enum.uniq(stored)) == 2_000
  end

  test "whatever is logged, the handler stays installed", %{config: config} do
    :logger.log(:error, %{pid: self(), ref: make_ref(), fun: fn -> :ok end}, %{})
    :logger.log(:warning, ~c"~p ~s", [%{a: 1}])
    :logger.log(:info, ~c"~z bad format", [1, 2])
    Logger.error(<<255, 254, 253>>)
    Logger.error(["nested ", [?c, "hardata ", [<<0xFF>>]]])
    Logger.info("with odd metadata", request_id: {:not, "a string"}, client_ip: self())
    Logger.info("the last one")

    assert Buffer.flush() == :ok
    assert {:ok, _handler} = :logger.get_handler_config(:low_telemetry)
    assert "the last one" in messages(config)
    assert length(messages(config)) == 7
  end

  @tag client: [max_buffer: 100, flush_interval_ms: 20]
  test "with the collector down, logging is not slowed and the overflow is counted", context do
    %{config: config, port: port, token: token, tmp_dir: tmp_dir} = context
    Logger.info("before the outage")
    assert Buffer.flush() == :ok

    CollectorHelper.stop()

    {microseconds, :ok} =
      :timer.tc(fn ->
        capture_log(fn -> for index <- 1..1_000, do: Logger.info("during #{index}") end)
        :ok
      end)

    # A thousand lines with nowhere to go, and the app barely notices.
    assert microseconds < 1_000_000
    assert %{buffered: 100, dropped: 900} = Buffer.stats()
    assert {:error, :unreachable} = Buffer.flush()

    # Its own failures are not fed back into the buffer.
    Process.sleep(200)
    assert %{buffered: 100, dropped: 900} = Buffer.stats()

    CollectorHelper.start(tmp_dir, port, token)
    assert eventually(fn -> Buffer.stats() == %{buffered: 0, dropped: 0} end, 5_000)

    # The collector runs inside this same VM, so its own start-up line is
    # logged too; only the lines of this test are looked at.
    stored = messages(config)
    during = Enum.filter(stored, &String.starts_with?(&1, "during "))

    assert hd(stored) == "before the outage"
    assert during == Enum.map(1..100, &"during #{&1}")
    assert [notice] = Enum.filter(stored, &String.starts_with?(&1, "low_telemetry dropped"))

    assert [_, dropped] =
             Regex.run(~r/^low_telemetry dropped (\d+) log events: the buffer was full$/, notice)

    assert String.to_integer(dropped) >= 900
  end

  @tag start_client: false
  test "a batch the collector refuses is discarded instead of blocking the rest", context do
    %{config: config, settings: settings, token: token} = context
    start_supervised!({Client, Config.load!(Keyword.put(settings, :token, "not-the-token"))})

    log =
      capture_log(fn ->
        Logger.info("sent with the wrong token")
        assert Buffer.flush() == :ok
      end)

    assert Buffer.stats() == %{buffered: 0, dropped: 0}
    assert messages(config) == []
    assert log =~ "the collector refused a batch (HTTP 401)"
    refute log =~ "not-the-token"
    refute log =~ token
  end

  test "what is buffered is sent when the app shuts down", %{config: config} do
    Logger.info("logged right before shutdown")
    stop_supervised!(Client)

    assert messages(config) == ["logged right before shutdown"]
    assert {:error, {:not_found, :low_telemetry}} = :logger.get_handler_config(:low_telemetry)
  end

  test "the client recovers when its sender is restarted", %{config: config} do
    Logger.info("before the crash")
    assert Buffer.flush() == :ok

    # Three times: a fourth restart within five seconds is one too many for
    # the supervisor, which is the next test.
    for round <- 1..3 do
      kill_sender()
      Logger.info("after crash #{round}")
    end

    assert Buffer.flush() == :ok
    assert installed_handlers() == 1
    assert messages(config) == ["before the crash" | Enum.map(1..3, &"after crash #{&1}")]
  end

  @tag client: [flush_interval_ms: 3_600_000]
  test "lines still buffered when the sender crashes are not lost", %{config: config} do
    Logger.info("buffered when it crashed")
    assert %{buffered: 1} = Buffer.stats()

    kill_sender()

    assert %{buffered: 1} = Buffer.stats()
    assert Buffer.flush() == :ok
    assert messages(config) == ["buffered when it crashed"]
  end

  @tag start_client: false
  @tag :capture_log
  test "a client that keeps crashing stops without taking the app down", context do
    restart_application(context.settings)
    assert installed_handlers() == 1

    for _attempt <- 1..6, pid = Process.whereis(Buffer) do
      Process.exit(pid, :kill)
      eventually(fn -> Process.whereis(Buffer) not in [nil, pid] end, 300)
    end

    assert eventually(fn -> installed_handlers() == 0 end)
    assert Process.whereis(Buffer) == nil
    assert Process.whereis(LowTelemetry.Queue) == nil
    assert List.keymember?(Application.started_applications(), :low_telemetry_client, 0)
    assert Logger.info("the app keeps logging") == :ok
  end

  test "the token never shows up in a crash of the client", %{token: token} do
    pid = Process.whereis(Buffer)
    reference = Process.monitor(pid)

    log =
      capture_log(fn ->
        send(pid, :flush)
        GenServer.cast(pid, :unexpected)
        assert_receive {:DOWN, ^reference, :process, ^pid, _reason}, 1_000
      end)

    refute log =~ token
    assert log =~ "LowTelemetry.Buffer"
  end
end
