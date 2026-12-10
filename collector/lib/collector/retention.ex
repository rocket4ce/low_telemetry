defmodule Collector.Retention do
  @moduledoc """
  Frees local disk: deletes files older than the retention window, and only
  those the store has confirmed (see `Collector.Archiver`).
  """

  alias Collector.{Archiver, Config, LogFile}

  @doc "Returns the files it deleted."
  @spec sweep(Config.t()) :: [Collector.Journal.file()]
  def sweep(%Config{} = config) do
    today = Config.today(config)

    for {app, date, kid} = file <- LogFile.list(config.data_dir),
        Date.diff(today, date) > config.retention_days,
        path = LogFile.path(config.data_dir, app, date, kid),
        Archiver.archived?(path) do
      Enum.each([path, path <> "-wal", path <> "-shm", Archiver.marker(path)], &File.rm/1)
      file
    end
  end
end
