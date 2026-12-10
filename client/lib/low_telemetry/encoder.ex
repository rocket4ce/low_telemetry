defmodule LowTelemetry.Encoder do
  @moduledoc """
  Turns a `:logger` event into one line of the collector's ingest contract.

  It must work for any event at all: whatever a process logs, with whatever
  metadata, the result is a valid JSON line and never an exception. Only
  metadata on the allow-list is sent, and every string goes through the
  redactor first.
  """

  alias LowTelemetry.{Config, Redactor}

  @max_value_bytes 4_096
  @max_id_bytes 255

  # Sent whenever present, besides the app's own allow-list.
  @always [:mfa, :line, :crash_reason]

  @type formatter :: {module(), term()}

  @doc "The formatter that renders the message exactly as the console would."
  @spec formatter(Config.t()) :: formatter()
  def formatter(%Config{max_message_bytes: max_bytes}),
    do: Logger.Formatter.new(format: "$message", truncate: max_bytes, colors: [enabled: false])

  @doc """
  One JSON line (without the newline) for the event.
  """
  @spec encode(:logger.log_event(), Config.t(), formatter()) :: binary()
  def encode(
        %{level: level, meta: meta} = event,
        %Config{} = config,
        {formatter, formatter_config}
      ) do
    message =
      event
      |> render(formatter, formatter_config)
      |> to_text()
      |> Redactor.redact(config.redactor)

    line =
      %{
        "ts" => timestamp(meta),
        "level" => Atom.to_string(level),
        "msg" => message,
        "host" => config.host,
        "source" => "logger"
      }
      |> put_request_id(meta, config)
      |> put_meta(meta, config)

    IO.iodata_to_binary(JSON.encode_to_iodata!(line))
  end

  # Microseconds since the epoch, as `:logger` stamps every event. Anything
  # else (the collector takes years 2000 to 2100) is replaced by the time now.
  @min_ts 946_684_800_000_000
  @max_ts 4_102_444_800_000_000

  defp timestamp(%{time: time}) when is_integer(time) and time >= @min_ts and time < @max_ts,
    do: time

  defp timestamp(_meta), do: System.os_time(:microsecond)

  defp put_request_id(line, %{request_id: request_id}, config) when is_binary(request_id) do
    Map.put(line, "request_id", request_id |> clean(config) |> cut(@max_id_bytes))
  end

  defp put_request_id(line, _meta, _config), do: line

  defp put_meta(line, meta, config) do
    allowed = Enum.uniq(config.metadata ++ @always) -- [:request_id]

    sent =
      for key <- allowed, is_map_key(meta, key), into: %{} do
        {Atom.to_string(key), value(key, Map.fetch!(meta, key), config)}
      end

    if sent == %{}, do: line, else: Map.put(line, "meta", sent)
  end

  defp value(:mfa, {module, function, arity}, _config)
       when is_atom(module) and is_atom(function) and is_integer(arity),
       do: Exception.format_mfa(module, function, arity)

  defp value(_key, value, _config) when is_number(value) or is_boolean(value) or is_nil(value),
    do: value

  defp value(_key, value, config) when is_binary(value), do: text(value, config)
  defp value(_key, value, config) when is_atom(value), do: text(Atom.to_string(value), config)

  # An IP address as the web server holds it.
  defp value(_key, {a, b, c, d} = ip, config)
       when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
       do: text(ip |> :inet.ntoa() |> List.to_string(), config)

  defp value(:crash_reason, {exception, stacktrace}, config)
       when is_exception(exception) and is_list(stacktrace),
       do: text(Exception.format(:error, exception, stacktrace), config)

  defp value(_key, value, config),
    do: text(inspect(value, limit: 50, printable_limit: @max_value_bytes), config)

  defp text(string, config), do: string |> clean(config) |> cut(@max_value_bytes)

  defp clean(string, config), do: string |> to_text() |> Redactor.redact(config.redactor)

  # The message as the console would show it. An event the formatter cannot
  # render is still worth a line.
  defp render(event, formatter, formatter_config) do
    safely(fn -> formatter.format(event, formatter_config) end) ||
      inspect(Map.get(event, :msg), limit: 50, printable_limit: @max_value_bytes)
  end

  # Whatever was logged, as valid UTF-8.
  defp to_text(chardata) do
    text =
      safely(fn -> IO.chardata_to_string(chardata) end) ||
        safely(fn -> IO.iodata_to_binary(chardata) end) ||
        "[unprintable]"

    String.replace_invalid(text)
  end

  defp safely(fun) do
    fun.()
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end

  defp cut(string, max_bytes) when byte_size(string) <= max_bytes, do: string

  defp cut(string, max_bytes),
    do: string |> binary_part(0, max_bytes) |> String.replace_invalid("") |> Kernel.<>("…")
end
