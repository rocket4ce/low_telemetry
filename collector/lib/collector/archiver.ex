defmodule Collector.Archiver do
  @moduledoc """
  Moves a finished file to the store as it is: one SQLCipher `.db`, already
  encrypted, that opens anywhere with the `sqlcipher` tool and its key.

      archive/<app>/<YYYY>/<MM>/<date>.<kid>.db

  A file counts as archived only once the store has confirmed its size and
  SHA-256. That is recorded in a `.archived` marker next to it, which is what
  allows the local copy to be deleted later.
  """

  alias Collector.{Config, Keys, LogFile, ObjectStore, Writer}

  @type error ::
          :in_use | :unavailable | :corrupt | :not_single_file | :mismatch | LogFile.error()

  @spec key(Config.slug(), Date.t(), Keys.kid()) :: String.t()
  def key(app, %Date{year: year, month: month} = date, kid) do
    month = month |> Integer.to_string() |> String.pad_leading(2, "0")
    "archive/#{app}/#{year}/#{month}/#{Date.to_iso8601(date)}.#{kid}.db"
  end

  @spec marker(Path.t()) :: Path.t()
  def marker(db_path), do: String.replace_suffix(db_path, ".db", ".archived")

  @spec archived?(Path.t()) :: boolean()
  def archived?(db_path), do: File.exists?(marker(db_path))

  @doc """
  Archives the file of `app` for `date` under `kid`. The journal of the file
  must already be complete; the caller ships it first.
  """
  @spec archive(Config.t(), Collector.Journal.file()) :: :ok | {:error, error()}
  def archive(%Config{} = config, {app, date, kid}) do
    path = LogFile.path(config.data_dir, app, date, kid)
    key = key(app, date, kid)

    with :ok <- Writer.release(config, app, date, kid),
         :ok <- finalize(config, app, date, kid, path),
         {:ok, size, sha256} <- fingerprint(path),
         :ok <- ObjectStore.put_file(config.object_store, key, path, sha256),
         :ok <- confirm(config.object_store, key, size, sha256) do
      File.write(marker(path), "#{key} #{size} #{sha256}\n")
    end
  end

  # Folds the write-ahead log into the main file and checks every page against
  # its HMAC, so that what is uploaded is one complete, uncorrupted file.
  defp finalize(config, app, date, kid, path) do
    with {:ok, conn} <- LogFile.open(config.data_dir, config.keys, app, date, kid, :readwrite) do
      integrity = LogFile.query(conn, "PRAGMA cipher_integrity_check")
      LogFile.close(conn)

      cond do
        integrity != {:ok, []} -> {:error, :corrupt}
        wal_left?(path) -> {:error, :not_single_file}
        true -> :ok
      end
    end
  end

  defp wal_left?(path) do
    case File.stat(path <> "-wal") do
      {:ok, %File.Stat{size: size}} -> size > 0
      {:error, _reason} -> false
    end
  end

  defp fingerprint(path) do
    sha256 =
      path
      |> File.stream!(1_048_576)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, File.stat!(path).size, sha256}
  rescue
    _error -> {:error, :cannot_open}
  end

  defp confirm(store, key, size, sha256) do
    case ObjectStore.head(store, key) do
      {:ok, %{size: ^size, sha256: ^sha256}} -> :ok
      {:ok, _different} -> {:error, :mismatch}
      {:error, _reason} -> {:error, :unavailable}
    end
  end
end
