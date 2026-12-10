defmodule Collector.Ingest do
  @moduledoc """
  Turns the body of an ingest request into validated entries.

  The body is untrusted: it is size-checked while it is inflated (so a small
  gzip cannot expand into gigabytes), and every line is validated on its own.
  """

  alias Collector.Entry

  @type limits :: %{
          required(:max_inflated_bytes) => pos_integer(),
          required(:max_lines) => pos_integer(),
          required(:max_msg_bytes) => pos_integer(),
          required(:max_meta_bytes) => pos_integer(),
          optional(atom()) => term()
        }
  @type error :: :bad_gzip | :too_large | :too_many_lines

  @doc """
  Returns the valid entries, in order, and how many lines were rejected.
  """
  @spec parse(binary(), :gzip | :identity, limits()) ::
          {:ok, [Entry.t()], rejected :: non_neg_integer()} | {:error, error()}
  def parse(body, encoding, limits) when is_binary(body) do
    with {:ok, ndjson} <- decode_body(body, encoding, limits.max_inflated_bytes),
         {:ok, lines} <- split_lines(ndjson, limits.max_lines) do
      {entries, rejected} = Enum.reduce(lines, {[], 0}, &collect(&1, &2, limits))
      {:ok, Enum.reverse(entries), rejected}
    end
  end

  defp collect(line, {entries, rejected}, limits) do
    case decode_line(line, limits) do
      {:ok, entry} -> {[entry | entries], rejected}
      :error -> {entries, rejected + 1}
    end
  end

  defp decode_body(body, :identity, max_bytes) do
    if byte_size(body) > max_bytes, do: {:error, :too_large}, else: {:ok, body}
  end

  defp decode_body(body, :gzip, max_bytes), do: gunzip(body, max_bytes)

  defp split_lines(ndjson, max_lines) do
    lines =
      for line <- :binary.split(ndjson, "\n", [:global]),
          line = String.trim_trailing(line, "\r"),
          line != "",
          do: line

    if length(lines) > max_lines, do: {:error, :too_many_lines}, else: {:ok, lines}
  end

  defp decode_line(line, limits) do
    case JSON.decode(line) do
      {:ok, decoded} -> Entry.from_map(decoded, limits)
      {:error, _reason} -> :error
    end
  end

  # Inflates a gzip stream, giving up as soon as the output passes `max_bytes`.
  defp gunzip(data, max_bytes) do
    zstream = :zlib.open()

    try do
      # 16 + 15 window bits: accept the gzip format only.
      :ok = :zlib.inflateInit(zstream, 31)

      with {:ok, inflated} <- inflate(zstream, :zlib.safeInflate(zstream, data), [], 0, max_bytes) do
        # Raises when the stream ended before its gzip trailer.
        :ok = :zlib.inflateEnd(zstream)
        {:ok, inflated}
      end
    rescue
      _error -> {:error, :bad_gzip}
    after
      :zlib.close(zstream)
    end
  end

  defp inflate(zstream, {status, output}, acc, size, max_bytes) do
    size = size + IO.iodata_length(output)

    cond do
      size > max_bytes -> {:error, :too_large}
      status == :finished -> {:ok, IO.iodata_to_binary([acc | output])}
      true -> inflate(zstream, :zlib.safeInflate(zstream, []), [acc | output], size, max_bytes)
    end
  end
end
