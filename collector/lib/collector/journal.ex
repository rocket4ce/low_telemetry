defmodule Collector.Journal do
  @moduledoc """
  The off-site copy of the rows that are not in an archived file yet.

  Every few seconds the new rows of each open file are packed into a segment,
  encrypted, and put in the object store. If the disk is lost, `restore/4`
  rebuilds the file from its segments.

  A segment is `gzip(one JSON array per row)` sealed with AES-256-GCM under the
  journal key of its file. Its object key says where it belongs:

      journal/<app>/<date>.<kid>/<seq>-<last_id>.seg

  and all of that is authenticated with the segment (as AAD), so a segment
  cannot be altered, moved to another file, reordered or renamed unnoticed.

  The position of a file's journal (last `seq`, last row id) is read from the
  store itself, never kept on the disk that might be lost.
  """

  alias Collector.{Config, Keys, LogFile, ObjectStore}
  alias Exqlite.Sqlite3

  @magic "LTJ1"
  @nonce_bytes 12
  @tag_bytes 16
  @segment_bytes 4_000_000
  @rows_per_step 200
  @max_segments_per_run 50

  @columns "id, ts, received_at, level, host, source, request_id, message, meta"

  @type cursor :: %{seq: non_neg_integer(), last_id: non_neg_integer()}
  @type file :: {Config.slug(), Date.t(), Keys.kid()}
  @type error ::
          :unavailable | :unknown_kid | :journal_gap | :tampered | :bad_segment | LogFile.error()

  @spec prefix(Config.slug(), Date.t(), Keys.kid()) :: String.t()
  def prefix(app, %Date{} = date, kid), do: "journal/#{app}/#{Date.to_iso8601(date)}.#{kid}/"

  @doc """
  Where the journal of a file stands, according to the store.
  """
  @spec cursor(Config.t(), file()) :: {:ok, cursor()} | {:error, error()}
  def cursor(%Config{} = config, {app, date, kid}) do
    with {:ok, segments} <- segments(config, app, date, kid) do
      case List.last(segments) do
        nil -> {:ok, %{seq: 0, last_id: 0}}
        {seq, last_id, _key} -> {:ok, %{seq: seq, last_id: last_id}}
      end
    end
  end

  @doc """
  Sends the rows after `cursor` to the store. Returns the new cursor and
  whether the file was fully caught up when it stopped.
  """
  @spec ship(Config.t(), file(), cursor()) ::
          {:ok, cursor(), caught_up? :: boolean()} | {:error, error()}
  def ship(%Config{} = config, {app, date, kid} = file, cursor) do
    with {:ok, key_fun} <- Keys.journal_key(config.keys, kid, app, date),
         {:ok, conn} <- LogFile.open(config.data_dir, config.keys, app, date, kid, :readonly) do
      try do
        ship_segments(config, file, key_fun, conn, cursor, @max_segments_per_run)
      after
        LogFile.close(conn, :readonly)
      end
    end
  end

  @doc """
  Rebuilds the file from its journal. Rows keep their ids and rows that are
  already there are left alone, so it can be run again, or on a file that has
  started to receive new rows. All or nothing: any gap or altered segment
  leaves the file as it was.
  """
  @spec restore(Config.t(), file()) :: {:ok, restored :: non_neg_integer()} | {:error, error()}
  def restore(%Config{} = config, {app, date, kid} = file) do
    with {:ok, key_fun} <- Keys.journal_key(config.keys, kid, app, date),
         {:ok, segments} <- segments(config, app, date, kid),
         {:ok, conn} <- LogFile.open(config.data_dir, config.keys, app, date, kid, :readwrite) do
      try do
        restore_segments(config, file, key_fun, conn, segments)
      after
        LogFile.close(conn)
      end
    end
  end

  @doc false
  @spec seal(Keys.key_fun(), file(), pos_integer(), pos_integer(), [list()]) :: binary()
  def seal(key_fun, file, seq, last_id, rows) do
    plaintext = rows |> Enum.map_intersperse("\n", &JSON.encode!/1) |> :zlib.gzip()
    nonce = :crypto.strong_rand_bytes(@nonce_bytes)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        key_fun.(),
        nonce,
        plaintext,
        aad(file, seq, last_id),
        true
      )

    <<@magic, nonce::binary, tag::binary, ciphertext::binary>>
  end

  @doc false
  @spec open(Keys.key_fun(), file(), pos_integer(), pos_integer(), binary()) ::
          {:ok, [list()]} | {:error, :tampered | :bad_segment}
  def open(
        key_fun,
        file,
        seq,
        last_id,
        <<@magic, nonce::binary-size(@nonce_bytes), tag::binary-size(@tag_bytes),
          ciphertext::binary>>
      ) do
    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           key_fun.(),
           nonce,
           ciphertext,
           aad(file, seq, last_id),
           tag,
           false
         ) do
      plaintext when is_binary(plaintext) -> decode_rows(plaintext)
      :error -> {:error, :tampered}
    end
  end

  def open(_key_fun, _file, _seq, _last_id, _other), do: {:error, :bad_segment}

  defp aad({app, date, kid}, seq, last_id),
    do: "#{@magic}|#{app}|#{Date.to_iso8601(date)}|#{kid}|#{seq}|#{last_id}"

  defp decode_rows(plaintext) do
    rows =
      for line <- plaintext |> :zlib.gunzip() |> :binary.split("\n", [:global]), line != "" do
        [id | _rest] = row = JSON.decode!(line)
        true = is_integer(id) and length(row) == 9
        row
      end

    {:ok, rows}
  rescue
    _error -> {:error, :bad_segment}
  end

  # -- shipping ---------------------------------------------------------------

  defp ship_segments(_config, _file, _key_fun, _conn, cursor, 0), do: {:ok, cursor, false}

  defp ship_segments(config, {app, date, kid} = file, key_fun, conn, cursor, segments_left) do
    case read_rows(conn, cursor.last_id) do
      {:ok, []} ->
        {:ok, cursor, true}

      {:ok, rows} ->
        seq = cursor.seq + 1
        [last_id | _rest] = List.last(rows)
        key = segment_key(app, date, kid, seq, last_id)

        with :ok <-
               ObjectStore.put(config.object_store, key, seal(key_fun, file, seq, last_id, rows)) do
          ship_segments(
            config,
            file,
            key_fun,
            conn,
            %{seq: seq, last_id: last_id},
            segments_left - 1
          )
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Reads rows after `last_id` until a segment's worth of bytes is gathered.
  defp read_rows(conn, last_id) do
    sql = "SELECT #{@columns} FROM logs WHERE id > ?1 ORDER BY id"

    case Sqlite3.prepare(conn, sql) do
      {:ok, statement} ->
        try do
          :ok = Sqlite3.bind(statement, [last_id])
          step_rows(conn, statement, [], 0)
        after
          Sqlite3.release(conn, statement)
        end

      {:error, _reason} ->
        {:error, :cannot_open}
    end
  end

  defp step_rows(_conn, _statement, acc, bytes) when bytes >= @segment_bytes,
    do: {:ok, acc |> Enum.reverse() |> Enum.concat()}

  defp step_rows(conn, statement, acc, bytes) do
    case Sqlite3.multi_step(conn, statement, @rows_per_step) do
      {:rows, rows} ->
        step_rows(conn, statement, [rows | acc], bytes + :erlang.external_size(rows))

      {:done, rows} ->
        {:ok, [rows | acc] |> Enum.reverse() |> Enum.concat()}

      _busy_or_error ->
        {:error, :cannot_open}
    end
  end

  # -- restoring --------------------------------------------------------------

  defp restore_segments(config, file, key_fun, conn, segments) do
    insert =
      "INSERT OR IGNORE INTO logs (#{@columns}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)"

    with :ok <- Sqlite3.execute(conn, "BEGIN IMMEDIATE"),
         {:ok, statement} <- Sqlite3.prepare(conn, insert) do
      result =
        try do
          Enum.reduce_while(segments, {:ok, 0, 0}, fn {seq, last_id, key},
                                                      {:ok, previous_id, restored} ->
            with {:ok, sealed} <- ObjectStore.get(config.object_store, key),
                 {:ok, rows} <- open(key_fun, file, seq, last_id, sealed),
                 :ok <- check_ids(rows, previous_id, last_id),
                 {:ok, inserted} <- insert_rows(conn, statement, rows, 0) do
              {:cont, {:ok, last_id, restored + inserted}}
            else
              {:error, :not_found} -> {:halt, {:error, :journal_gap}}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)
        after
          Sqlite3.release(conn, statement)
        end

      finish_restore(conn, result)
    else
      _error -> {:error, :cannot_open}
    end
  end

  defp finish_restore(conn, {:ok, _last_id, restored}) do
    case Sqlite3.execute(conn, "COMMIT") do
      :ok -> {:ok, restored}
      {:error, _reason} -> rollback(conn, :cannot_open)
    end
  end

  defp finish_restore(conn, {:error, reason}), do: rollback(conn, reason)

  defp rollback(conn, reason) do
    Sqlite3.execute(conn, "ROLLBACK")
    {:error, reason}
  end

  # A segment holds the ids after the previous segment, in order, up to the id in its name.
  defp check_ids(rows, previous_id, last_id) do
    ids = Enum.map(rows, &hd/1)

    ordered? = ids != [] and ids == Enum.sort(ids) and ids == Enum.uniq(ids)

    if ordered? and hd(ids) > previous_id and List.last(ids) == last_id,
      do: :ok,
      else: {:error, :tampered}
  end

  defp insert_rows(_conn, _statement, [], inserted), do: {:ok, inserted}

  defp insert_rows(conn, statement, [row | rest], inserted) do
    with :ok <- Sqlite3.bind(statement, row),
         :done <- Sqlite3.step(conn, statement),
         {:ok, changes} <- Sqlite3.changes(conn) do
      insert_rows(conn, statement, rest, inserted + changes)
    else
      _error -> {:error, :bad_segment}
    end
  end

  # -- segment names ----------------------------------------------------------

  defp segment_key(app, date, kid, seq, last_id) do
    sequence = seq |> Integer.to_string() |> String.pad_leading(8, "0")
    "#{prefix(app, date, kid)}#{sequence}-#{last_id}.seg"
  end

  # The segments of a file in order. They must be numbered 1..n with growing ids.
  defp segments(config, app, date, kid) do
    with {:ok, keys} <- ObjectStore.list(config.object_store, prefix(app, date, kid)) do
      segments = keys |> Enum.map(&parse_segment_key/1) |> Enum.sort()
      seqs = Enum.map(segments, fn {seq, _last_id, _key} -> seq end)
      last_ids = Enum.map(segments, fn {_seq, last_id, _key} -> last_id end)

      if seqs == Enum.to_list(1..length(segments)//1) and last_ids == Enum.sort(last_ids) and
           last_ids == Enum.uniq(last_ids),
         do: {:ok, segments},
         else: {:error, :journal_gap}
    end
  end

  defp parse_segment_key(key) do
    with [sequence, rest] <- key |> Path.basename() |> String.split("-", parts: 2),
         {seq, ""} <- Integer.parse(sequence),
         {last_id, ".seg"} <- Integer.parse(rest),
         true <- seq > 0 and last_id > 0 do
      {seq, last_id, key}
    else
      _other -> {0, 0, key}
    end
  end
end
