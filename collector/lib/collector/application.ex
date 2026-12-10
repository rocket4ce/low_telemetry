defmodule Collector.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      if Application.get_env(:collector, :autostart, true) do
        [{Collector.Instance, Collector.Config.from_env!(System.get_env())}]
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: Collector.Supervisor)
  end
end
