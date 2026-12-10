defmodule Collector.Query do
  @moduledoc """
  Read-only SQL over the files this collector still has on disk, for an
  operator on the droplet:

      bin/collector rpc 'Collector.Query.run("shop", "SELECT level, message FROM logs ORDER BY id DESC LIMIT 20")'

  The files are opened read-only, so a statement that writes fails. Days
  already removed from this disk are in the archive: see `scripts/lt-query`.
  """

  alias Collector.{Config, LogFile}

  @max_rows 1_000

  @doc "Runs `sql` on today's file of `app` (UTC) and prints the rows."
  @spec run(String.t(), String.t()) :: :ok
  def run(app, sql), do: run(app, "today", sql)

  @doc "Runs `sql` on the file of `app` for `day` (`YYYY-MM-DD`) and prints the rows."
  @spec run(String.t(), String.t(), String.t()) :: :ok
  def run(app, day, sql),
    do: IO.puts(report(Config.from_env!(System.get_env()), app, day, sql))

  @doc "What `run/3` prints."
  @spec report(Config.t(), String.t(), String.t(), String.t()) :: String.t()
  def report(%Config{} = config, app, day, sql) do
    with {:ok, date} <- date(config, day),
         {:ok, kids} <- kids(config, app, date),
         {:ok, tables} <- collect(kids, &select(config, app, date, &1, sql)) do
      Enum.join(tables, "\n\n")
    else
      {:error, message} -> "error: " <> message
    end
  end

  defp date(config, "today"), do: {:ok, Config.today(config)}

  defp date(_config, day) do
    case Date.from_iso8601(day) do
      {:ok, date} -> {:ok, date}
      {:error, _reason} -> {:error, "the day must be YYYY-MM-DD"}
    end
  end

  # One file per key the day was written under: two only on the day of a rotation.
  defp kids(config, app, date) do
    case for {^app, ^date, kid} <- LogFile.list(config.data_dir), do: kid do
      [] -> {:error, "this disk has no file of that app for #{date}"}
      kids -> {:ok, Enum.sort(kids)}
    end
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, done ++ [result]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp select(config, app, date, kid, sql) do
    case LogFile.open(config.data_dir, config.keys, app, date, kid, :readonly) do
      {:ok, conn} ->
        try do
          with {:ok, table} <- LogFile.select(conn, sql, @max_rows),
               do: {:ok, format(table, "#{app} #{date} (key #{kid})")}
        after
          LogFile.close(conn, :readonly)
        end

      {:error, _reason} ->
        {:error, "the file under key #{kid} cannot be opened"}
    end
  end

  defp format(%{columns: columns, rows: rows, more?: more?}, title) do
    count = if more?, do: "first #{length(rows)} rows, add a LIMIT", else: "#{length(rows)} rows"

    Enum.map_join(
      ["-- #{title}: #{count}", Enum.join(columns, " | ") | Enum.map(rows, &row/1)],
      "\n",
      & &1
    )
  end

  defp row(values), do: Enum.map_join(values, " | ", &cell/1)

  defp cell(nil), do: "NULL"
  defp cell(value) when is_integer(value) or is_float(value), do: to_string(value)

  # One row per line, whatever the message holds.
  defp cell(value) when is_binary(value) do
    if String.valid?(value),
      do: value |> String.replace("\\", "\\\\") |> String.replace("\n", "\\n"),
      else: "x'" <> Base.encode16(value, case: :lower) <> "'"
  end
end
