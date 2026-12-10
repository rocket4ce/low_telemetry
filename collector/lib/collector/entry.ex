defmodule Collector.Entry do
  @moduledoc """
  One validated log event. The only way to build one from outside data is
  `from_map/2`, so a `%Collector.Entry{}` is always safe to write.
  """

  @enforce_keys [:ts, :level, :message, :source]
  defstruct [:ts, :level, :message, :source, :host, :request_id, :meta]

  @levels ~w(debug info notice warning error critical alert emergency)a
  @level_names Enum.map(@levels, &Atom.to_string/1)
  @level_by_name Map.new(@levels, &{Atom.to_string(&1), &1})

  # Microseconds since the Unix epoch. The range rejects a client that sends
  # seconds or milliseconds by mistake instead of storing rows dated 1970.
  @min_ts 946_684_800_000_000
  @max_ts 4_102_444_800_000_000

  @truncated_meta ~s({"_truncated":true})
  @truncated_suffix "…[truncated]"

  @type level ::
          :debug | :info | :notice | :warning | :error | :critical | :alert | :emergency
  @type t :: %__MODULE__{
          ts: pos_integer(),
          level: level(),
          message: String.t(),
          source: String.t(),
          host: String.t() | nil,
          request_id: String.t() | nil,
          meta: String.t() | nil
        }
  @type limits :: %{
          required(:max_msg_bytes) => pos_integer(),
          required(:max_meta_bytes) => pos_integer(),
          optional(atom()) => term()
        }

  @spec levels() :: [level(), ...]
  def levels, do: @levels

  @doc """
  Builds an entry from one decoded line of the ingest contract.
  Returns `:error` when the line does not meet the contract.
  """
  @spec from_map(term(), limits()) :: {:ok, t()} | :error
  def from_map(%{"ts" => ts, "level" => level, "msg" => msg} = map, limits)
      when is_integer(ts) and ts >= @min_ts and ts < @max_ts and is_binary(msg) and
             level in @level_names do
    with {:ok, host} <- optional_string(map, "host", 255),
         {:ok, request_id} <- optional_string(map, "request_id", 255),
         {:ok, source} <- optional_string(map, "source", 64),
         {:ok, meta} <- meta(map, limits.max_meta_bytes) do
      {:ok,
       %__MODULE__{
         ts: ts,
         level: Map.fetch!(@level_by_name, level),
         message: truncate(msg, limits.max_msg_bytes, @truncated_suffix),
         source: source || "logger",
         host: host,
         request_id: request_id,
         meta: meta
       }}
    end
  end

  def from_map(_other, _limits), do: :error

  defp optional_string(map, key, max_bytes) do
    case map do
      %{^key => nil} -> {:ok, nil}
      %{^key => value} when is_binary(value) -> {:ok, truncate(value, max_bytes, "")}
      %{^key => _other} -> :error
      %{} -> {:ok, nil}
    end
  end

  defp meta(map, max_bytes) do
    case map do
      %{"meta" => nil} ->
        {:ok, nil}

      %{"meta" => meta} when is_map(meta) ->
        json = JSON.encode!(meta)
        {:ok, if(byte_size(json) > max_bytes, do: @truncated_meta, else: json)}

      %{"meta" => _other} ->
        :error

      %{} ->
        {:ok, nil}
    end
  end

  # Cuts at `max_bytes` without splitting a UTF-8 character.
  defp truncate(binary, max_bytes, _suffix) when byte_size(binary) <= max_bytes, do: binary

  defp truncate(binary, max_bytes, suffix) do
    binary |> binary_part(0, max_bytes) |> drop_partial_character(3) |> Kernel.<>(suffix)
  end

  defp drop_partial_character(binary, attempts_left) do
    cond do
      String.valid?(binary) ->
        binary

      attempts_left == 0 ->
        ""

      true ->
        binary
        |> binary_part(0, byte_size(binary) - 1)
        |> drop_partial_character(attempts_left - 1)
    end
  end
end
