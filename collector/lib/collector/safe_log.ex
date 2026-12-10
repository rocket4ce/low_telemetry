defmodule Collector.SafeLog do
  @moduledoc """
  Logs failures without their data.

  The collector's own stdout is not encrypted, so it must never carry what it
  stores (log lines) or what protects it (keys, tokens). An exception message
  or the arguments in a stack trace can hold either, so only the exception
  type and the code locations are logged.
  """

  require Logger

  @spec failure(String.t(), :error | :exit | :throw, term(), Exception.stacktrace()) :: :ok
  def failure(what, kind, reason, stacktrace) do
    reason = if kind == :error, do: Exception.normalize(:error, reason, stacktrace), else: reason
    Logger.error([what, ": ", describe(kind, reason), " at ", locations(stacktrace)])
  end

  @doc """
  Reduces an exit reason to what is safe to print: which error it was and
  where, without the exception's fields or the arguments of the failing call.
  """
  @spec scrub_reason(term()) :: term()
  def scrub_reason(reason) when is_atom(reason), do: reason
  def scrub_reason({:shutdown, _detail}), do: :shutdown

  def scrub_reason({error, stacktrace}) when is_list(stacktrace),
    do: {:redacted, describe(:error, error), locations(stacktrace)}

  def scrub_reason(_other), do: :redacted

  defp describe(:error, %struct{}) when is_atom(struct), do: inspect(struct)
  defp describe(:error, reason) when is_atom(reason), do: "error #{reason}"
  defp describe(:error, {reason, _detail}) when is_atom(reason), do: "error #{reason}"
  defp describe(kind, _reason), do: Atom.to_string(kind)

  defp locations(stacktrace) do
    stacktrace
    |> Enum.take(4)
    |> Enum.map_join(" < ", fn
      {module, function, arity_or_args, _location} ->
        arity = if is_list(arity_or_args), do: length(arity_or_args), else: arity_or_args
        Exception.format_mfa(module, function, arity)

      _other ->
        "?"
    end)
  end
end
