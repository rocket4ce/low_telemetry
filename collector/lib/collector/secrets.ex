defmodule Collector.Secrets do
  @moduledoc """
  Generates the secrets the collector is configured with.
  """

  @doc """
  A new ingest token for an app and the line that goes in `LT_TOKEN_HASHES`.
  The token itself is not stored anywhere: it is given to the app, and the
  collector only ever sees its hash.
  """
  @spec new_token(String.t()) :: %{token: String.t(), hash_entry: String.t()}
  def new_token(slug) do
    Collector.Config.valid_slug?(slug) || raise ArgumentError, "slug must be [a-z0-9_]{1,40}"

    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    hash = :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
    %{token: token, hash_entry: "#{slug}:#{hash}"}
  end

  @doc """
  A new master key and the entry that goes in `LT_KEYS`.
  """
  @spec new_key(String.t()) :: %{keys_entry: String.t()}
  def new_key(kid) do
    Collector.Config.valid_kid?(kid) || raise ArgumentError, "key id must be [a-z0-9]{1,16}"
    %{keys_entry: "#{kid}:#{Base.encode64(:crypto.strong_rand_bytes(32))}"}
  end
end
