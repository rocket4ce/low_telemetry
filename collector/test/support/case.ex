defmodule Collector.Case do
  @moduledoc """
  Helpers to run a real collector against a temporary directory.
  """

  use ExUnit.CaseTemplate

  alias Collector.{Config, Keys, LogFile}
  alias Collector.ObjectStore.Local

  using do
    quote do
      import Collector.Case
      alias Collector.{Config, Keys, LogFile}
    end
  end

  @contract Path.expand("../../../contract/ingest", __DIR__)

  def contract(name), do: File.read!(Path.join(@contract, name))

  def contract_lines(name), do: name |> contract() |> String.split("\n", trim: true)

  @doc """
  A config with fresh random secrets. Returns the secrets next to it so tests
  can present tokens and check that nothing leaks.
  """
  def new_setup(tmp_dir, overrides \\ []) do
    masters = Keyword.get_lazy(overrides, :masters, fn -> %{"k1" => random_key()} end)
    active_kid = Keyword.get(overrides, :active_kid, "k1")
    apps = Keyword.get(overrides, :apps, ["shop", "backoffice"])

    tokens =
      Map.new(apps, &{&1, Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)})

    config =
      struct!(
        %Config{
          data_dir: Path.join(tmp_dir, "data"),
          ip: {127, 0, 0, 1},
          port: 0,
          keys: Keys.new(masters, active_kid),
          tokens: Enum.map(tokens, fn {app, token} -> {:crypto.hash(:sha256, token), app} end),
          object_store: Local.new(Path.join(tmp_dir, "store")),
          retention_days: 14,
          # Tests run the background steps by hand.
          journal_interval_ms: 3_600_000
        },
        Keyword.drop(overrides, [:masters, :active_kid, :apps])
      )

    %{config: config, tokens: tokens, masters: masters}
  end

  def random_key, do: :crypto.strong_rand_bytes(32)

  @doc "Starts the collector and returns its base URL."
  def start_collector(%Config{} = config) do
    ExUnit.Callbacks.start_supervised!({Collector.Instance, config})

    {_id, server, _type, _modules} =
      Collector.Instance
      |> Supervisor.which_children()
      |> Enum.find(fn {id, _pid, _type, modules} ->
        match?({Bandit, _ref}, id) or modules == [Bandit]
      end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  def stop_collector, do: ExUnit.Callbacks.stop_supervised!(Collector.Instance)

  @doc "A clock the test moves by hand. Returns `{now_us_fun, set_fun}`."
  def fake_clock(%DateTime{} = start) do
    clock =
      ExUnit.Callbacks.start_supervised!({Agent, fn -> DateTime.to_unix(start, :microsecond) end})

    {fn -> Agent.get(clock, & &1) end,
     fn %DateTime{} = now ->
       Agent.update(clock, fn _ -> DateTime.to_unix(now, :microsecond) end)
     end}
  end

  def post(base_url, token, body, opts \\ []) do
    headers =
      [{"content-type", "application/x-ndjson"}] ++
        if(token, do: [{"authorization", "Bearer " <> token}], else: []) ++
        Keyword.get(opts, :headers, [])

    {body, headers} =
      if Keyword.get(opts, :gzip, true),
        do: {:zlib.gzip(body), [{"content-encoding", "gzip"} | headers]},
        else: {body, headers}

    Req.post!(base_url <> "/api/ingest",
      body: body,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  @doc "Reads rows from the file of `app` for `date` the way an operator would."
  def rows(%Config{} = config, app, date, sql, args \\ [], kid \\ nil) do
    kid = kid || config.keys.active_kid
    {:ok, conn} = LogFile.open(config.data_dir, config.keys, app, date, kid, :readonly)

    try do
      {:ok, rows} = LogFile.query(conn, sql, args)
      rows
    after
      LogFile.close(conn, :readonly)
    end
  end

  @all_columns "id, ts, received_at, level, host, source, request_id, message, meta"

  @doc "Every row of a file, complete, in order."
  def all_rows(%Config{} = config, app, date, kid \\ nil),
    do: rows(config, app, date, "SELECT #{@all_columns} FROM logs ORDER BY id", [], kid)

  @doc "A line of the contract with its own message."
  def line(message, fields \\ %{}) do
    JSON.encode!(Map.merge(%{ts: 1_765_382_400_000_001, level: "info", msg: message}, fields))
  end

  @doc "The objects in the local store under `prefix`, as `{key, path}`."
  def stored(%Config{object_store: {Local, %{root: root}}}, prefix) do
    {:ok, keys} = Local.list(%{root: root}, prefix)
    Enum.map(keys, &{&1, Path.join([root, "objects", &1])})
  end

  def stored(%Config{object_store: {Collector.TestStore, %{inner: inner}}} = config, prefix),
    do: stored(%{config | object_store: inner}, prefix)

  def db_files(%Config{data_dir: data_dir}, app) do
    case File.ls(Path.join(data_dir, app)) do
      {:ok, names} -> names |> Enum.filter(&String.ends_with?(&1, ".db")) |> Enum.sort()
      {:error, :enoent} -> []
    end
  end

  @doc "Every way a 32-byte secret could end up rendered in text."
  def renderings(secret) when is_binary(secret) do
    [
      secret,
      Base.encode16(secret, case: :lower),
      Base.encode16(secret, case: :upper),
      Base.encode64(secret),
      Base.url_encode64(secret, padding: false),
      inspect(secret, limit: :infinity, binaries: :as_binaries),
      secret |> :binary.bin_to_list() |> Enum.join(",")
    ]
  end
end
