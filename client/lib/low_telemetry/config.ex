defmodule LowTelemetry.Config do
  @moduledoc """
  The client's settings, checked once when the app boots.

      config :low_telemetry_client,
        url: System.get_env("LT_URL"),
        token: System.get_env("LT_TOKEN"),
        metadata: [:request_id, :client_ip]

  With neither `url` nor `token` the client is off and does nothing, which is
  how development and test run. A half-filled or unsafe configuration stops the
  boot: that is found at deploy time instead of as silently missing logs.
  """

  alias LowTelemetry.Redactor

  @enforce_keys [:url, :token, :metadata, :host, :redactor]
  defstruct [
    :url,
    :token,
    :metadata,
    :host,
    :redactor,
    flush_interval_ms: 1_000,
    batch_size: 500,
    max_buffer: 10_000,
    max_message_bytes: 32_000,
    receive_timeout_ms: 10_000
  ]

  @type t :: %__MODULE__{
          url: String.t(),
          token: (-> String.t()),
          metadata: [atom()],
          host: String.t(),
          redactor: Redactor.t(),
          flush_interval_ms: pos_integer(),
          batch_size: pos_integer(),
          max_buffer: pos_integer(),
          max_message_bytes: pos_integer(),
          receive_timeout_ms: pos_integer()
        }

  @loopback ["localhost", "127.0.0.1", "::1"]
  @numeric [:flush_interval_ms, :batch_size, :max_buffer, :max_message_bytes, :receive_timeout_ms]

  @doc """
  Returns `:disabled` or a validated config. Raises on anything in between.
  """
  @spec load!(keyword()) :: :disabled | t()
  def load!(settings) when is_list(settings) do
    case {blank_to_nil(settings[:url]), blank_to_nil(settings[:token])} do
      {nil, nil} ->
        :disabled

      {nil, _token} ->
        invalid!("has a token but no url")

      {_url, nil} ->
        invalid!("has a url but no token")

      {url, token} ->
        struct!(
          %__MODULE__{
            url: ingest_url!(url),
            # In a closure, so that it is not printed with the process state.
            token: fn -> token end,
            metadata: metadata!(Keyword.get(settings, :metadata, [:request_id])),
            host: Keyword.get_lazy(settings, :host, &default_host/0),
            redactor: Redactor.new(Keyword.get(settings, :redact, []))
          },
          numbers!(settings)
        )
    end
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value) when is_binary(value), do: value
  defp blank_to_nil(_other), do: invalid!("url and token must be strings")

  # HTTPS always, except towards this same machine (development and tests).
  defp ingest_url!(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        url

      %URI{scheme: "http", host: host} when host in @loopback ->
        url

      %URI{scheme: "http"} ->
        invalid!("url must use https: logs and the token would travel in the clear")

      _other ->
        invalid!("url is not a valid https URL")
    end
  end

  defp metadata!(keys) do
    if is_list(keys) and Enum.all?(keys, &is_atom/1),
      do: Enum.uniq(keys),
      else: invalid!("metadata must be a list of atoms; :all is not accepted")
  end

  defp numbers!(settings) do
    for key <- @numeric, Keyword.has_key?(settings, key) do
      value = settings[key]
      (is_integer(value) and value > 0) || invalid!("#{key} must be a positive integer")
      {key, value}
    end
  end

  defp default_host do
    case node() do
      :nonode@nohost ->
        {:ok, hostname} = :inet.gethostname()
        List.to_string(hostname)

      node ->
        Atom.to_string(node)
    end
  end

  @spec invalid!(String.t()) :: no_return()
  defp invalid!(problem), do: raise(ArgumentError, "low_telemetry_client config #{problem}")
end
