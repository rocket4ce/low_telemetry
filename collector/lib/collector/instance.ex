defmodule Collector.Instance do
  @moduledoc """
  The running collector for one validated `Collector.Config`.
  """

  use Supervisor

  alias Collector.{Config, LogFile}

  def start_link(%Config{} = config),
    do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @impl true
  def init(%Config{} = config) do
    LogFile.assert_cipher!()
    File.mkdir_p!(config.data_dir)
    File.chmod!(config.data_dir, 0o700)

    # Order matters: lost files are rebuilt before the HTTP server can create
    # new ones in their place.
    children = [
      {Collector.Recovery, config},
      {Registry, keys: :unique, name: Collector.WriterRegistry},
      {DynamicSupervisor, name: Collector.WriterSupervisor, strategy: :one_for_one},
      {Collector.Maintenance, config},
      {Bandit, plug: {Collector.Router, config}, ip: config.ip, port: config.port}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
