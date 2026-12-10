defmodule LowTelemetry.CollectorHelper do
  @moduledoc """
  Runs the real collector for the client's tests.
  """

  alias Collector.{Config, Keys, LogFile, ObjectStore}

  @app "shop"

  @doc "Starts a collector on `port` (0 picks one). Returns its url, token and config."
  def start(tmp_dir, port \\ 0, token \\ nil) do
    token = token || Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    config = %Config{
      data_dir: Path.join(tmp_dir, "data"),
      ip: {127, 0, 0, 1},
      port: port,
      keys: keys(tmp_dir),
      tokens: [{:crypto.hash(:sha256, token), @app}],
      object_store: ObjectStore.Local.new(Path.join(tmp_dir, "store")),
      retention_days: 14,
      journal_interval_ms: 3_600_000
    }

    ExUnit.Callbacks.start_supervised!({Collector.Instance, config})

    {_id, server, _type, _modules} =
      Collector.Instance
      |> Supervisor.which_children()
      |> Enum.find(fn {id, _pid, _type, _modules} -> match?({Bandit, _ref}, id) end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}/api/ingest", port: port, token: token, config: config}
  end

  def stop, do: ExUnit.Callbacks.stop_supervised!(Collector.Instance)

  # The same key across restarts within a test, kept next to its data.
  defp keys(tmp_dir) do
    path = Path.join(tmp_dir, "master.key")
    unless File.exists?(path), do: File.write!(path, :crypto.strong_rand_bytes(32))
    Keys.new(%{"k1" => File.read!(path)}, "k1")
  end

  @doc "Rows the collector has stored today."
  def rows(%Config{} = config, sql, args \\ []) do
    case LogFile.open(config.data_dir, config.keys, @app, Date.utc_today(), "k1", :readonly) do
      {:ok, conn} ->
        try do
          {:ok, rows} = LogFile.query(conn, sql, args)
          rows
        after
          LogFile.close(conn, :readonly)
        end

      {:error, :cannot_open} ->
        []
    end
  end

  @doc "Polls until `fun` returns something truthy, for at most `timeout_ms`."
  def eventually(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      result = fun.() ->
        result

      System.monotonic_time(:millisecond) > deadline ->
        nil

      true ->
        Process.sleep(20)
        poll(fun, deadline)
    end
  end
end
