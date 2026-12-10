defmodule LowTelemetry.Redactor do
  @moduledoc """
  Masks sensitive values before a log line leaves the app.

  What is never sent cannot leak, whatever happens to the transport, the
  collector or its storage. When in doubt it masks: losing a number in a log
  line is cheaper than shipping a card or a national id.

  Each match is replaced by `[REDACTED:<kind>]`.
  """

  @enforce_keys [:patterns, :assignment, :digit_run, :group_separator]
  defstruct [:patterns, :assignment, :digit_run, :group_separator]

  @type t :: %__MODULE__{
          patterns: [{kind :: String.t(), Regex.t()}],
          assignment: Regex.t(),
          digit_run: Regex.t(),
          group_separator: Regex.t()
        }

  @builtin [
    {"email", ~S"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"},
    # Chilean RUT, with or without dots: 12.345.678-9, 12345678-K.
    {"rut", ~S"\d{1,2}\.?\d{3}\.?\d{3}-[\dkK]"},
    {"jwt", ~S"eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]*"},
    {"token", ~S"(?i)(?<=bearer )\s*[A-Za-z0-9\-._~+\/]+=*"}
  ]

  # A name that suggests a secret, then `=`, `:` or `=>` (quotes optional),
  # then the value: password=hunter2, "api_key": "abc", secret_token => "xyz".
  @assignment ~S"(?i)([a-z0-9_\-]*(?:password|passwd|secret|token|api[_\-]?key|access[_\-]?key|authorization|cookie)[a-z0-9_\-]*)" <>
                ~S/(["']?\s*(?:=>|[:=])\s*["']?)/ <>
                ~S/(?!\[REDACTED)[^\s"',;&})\]]+/

  # Groups of digits split by single spaces or dashes, as long as it goes.
  # Which part of it is a card, if any, is decided in `mask_cards/2`.
  @digit_run ~S"(?<!\d)\d+(?:[ \-]\d+)*(?!\d)"
  @group_separator ~S"[ \-]"

  @card_digits 13..19

  @doc """
  Compiles the built-in patterns plus the app's own, given as
  `[{kind, "regex source" | ~r/regex/}]`.
  """
  @spec new([{String.t() | atom(), String.t() | Regex.t()}]) :: t()
  def new(extra \\ []) do
    %__MODULE__{
      patterns: for({kind, source} <- @builtin ++ extra, do: {to_string(kind), compile!(source)}),
      assignment: Regex.compile!(@assignment),
      digit_run: Regex.compile!(@digit_run),
      group_separator: Regex.compile!(@group_separator)
    }
  end

  defp compile!(%Regex{} = regex), do: Regex.compile!(Regex.source(regex), Regex.opts(regex))
  defp compile!(source) when is_binary(source), do: Regex.compile!(source)

  @spec redact(String.t(), t()) :: String.t()
  def redact(text, %__MODULE__{} = redactor) when is_binary(text) do
    redactor.patterns
    |> Enum.reduce(text, fn {kind, regex}, text ->
      Regex.replace(regex, text, "[REDACTED:#{kind}]")
    end)
    |> then(&Regex.replace(redactor.assignment, &1, "\\1\\2[REDACTED:secret]"))
    |> then(&Regex.replace(redactor.digit_run, &1, fn run -> mask_cards(run, redactor) end))
  end

  # A card number is either one group of 13 to 19 digits, or several groups the
  # way cards are printed (4111 1111 1111 1111), and it passes the Luhn check.
  # Every group of the run is tried as the start of one, so that a stray number
  # before or after a card does not hide it.
  defp mask_cards(run, redactor) do
    [first | rest] = Regex.split(redactor.group_separator, run, include_captures: true)

    groups = [
      first | rest |> Enum.chunk_every(2) |> Enum.map(fn [_separator, group] -> group end)
    ]

    separators = rest |> Enum.chunk_every(2) |> Enum.map(&hd/1)

    groups |> mask_groups(separators, []) |> IO.iodata_to_binary()
  end

  defp mask_groups([], _separators, acc), do: Enum.reverse(acc)

  defp mask_groups([group | rest_groups] = groups, separators, acc) do
    case card_length(groups) do
      nil ->
        {separator, rest_separators} = pop(separators)
        mask_groups(rest_groups, rest_separators, [separator, group | acc])

      count ->
        {separator, rest_separators} = separators |> Enum.drop(count - 1) |> pop()

        mask_groups(Enum.drop(groups, count), rest_separators, [
          separator,
          "[REDACTED:card]" | acc
        ])
    end
  end

  defp pop([]), do: {"", []}
  defp pop([separator | rest]), do: {separator, rest}

  # How many groups, starting at the first, make up a card: the longest match.
  defp card_length(groups) do
    groups
    |> Enum.scan({0, []}, fn group, {count, taken} -> {count + 1, taken ++ [group]} end)
    |> Enum.take_while(fn {_count, taken} -> digit_count(taken) <= @card_digits.last end)
    |> Enum.reverse()
    |> Enum.find_value(fn {count, taken} -> if card?(taken), do: count end)
  end

  defp card?(groups) do
    digit_count(groups) in @card_digits and card_shape?(groups) and
      luhn?(for <<char <- Enum.join(groups)>>, do: char - ?0)
  end

  defp card_shape?([_single]), do: true

  defp card_shape?([first | _rest] = groups),
    do:
      length(groups) >= 3 and byte_size(first) == 4 and
        Enum.all?(groups, &(byte_size(&1) in 3..6))

  defp digit_count(groups), do: groups |> Enum.map(&byte_size/1) |> Enum.sum()

  @doc false
  @spec luhn?([0..9]) :: boolean()
  def luhn?(digits) do
    sum =
      digits
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn {digit, index}, sum ->
        doubled = if rem(index, 2) == 1, do: digit * 2, else: digit
        sum + if(doubled > 9, do: doubled - 9, else: doubled)
      end)

    rem(sum, 10) == 0
  end
end
