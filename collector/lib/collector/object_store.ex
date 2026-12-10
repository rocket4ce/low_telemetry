defmodule Collector.ObjectStore do
  @moduledoc """
  Where encrypted journal segments and archived files go.

  Everything handed to a store is already encrypted, so a store never needs a
  key and a leaked bucket exposes nothing readable.

  The collector never deletes objects: the bucket's lifecycle rules do. That
  keeps a bug here from being able to destroy the copy that exists for the day
  the local disk is lost.
  """

  @type t :: {module(), term()}
  @type key :: String.t()
  @type error :: {:error, :not_found | :unavailable}

  @callback put(opts :: term(), key(), body :: binary()) :: :ok | {:error, :unavailable}
  @callback put_file(opts :: term(), key(), Path.t(), sha256_hex :: String.t()) ::
              :ok | {:error, :unavailable}
  @callback get(opts :: term(), key()) :: {:ok, binary()} | error()
  @callback head(opts :: term(), key()) ::
              {:ok, %{size: non_neg_integer(), sha256: String.t() | nil}} | error()
  @callback list(opts :: term(), prefix :: String.t()) :: {:ok, [key()]} | {:error, :unavailable}
  @callback list_prefixes(opts :: term(), prefix :: String.t()) ::
              {:ok, [String.t()]} | {:error, :unavailable}

  @spec put(t(), key(), binary()) :: :ok | {:error, :unavailable}
  def put({module, opts}, key, body), do: module.put(opts, key, body)

  @doc "Uploads a file and records its SHA-256 next to it."
  @spec put_file(t(), key(), Path.t(), String.t()) :: :ok | {:error, :unavailable}
  def put_file({module, opts}, key, path, sha256_hex),
    do: module.put_file(opts, key, path, sha256_hex)

  @spec get(t(), key()) :: {:ok, binary()} | error()
  def get({module, opts}, key), do: module.get(opts, key)

  @spec head(t(), key()) :: {:ok, %{size: non_neg_integer(), sha256: String.t() | nil}} | error()
  def head({module, opts}, key), do: module.head(opts, key)

  @doc "Every key under `prefix`, sorted."
  @spec list(t(), String.t()) :: {:ok, [key()]} | {:error, :unavailable}
  def list({module, opts}, prefix), do: module.list(opts, prefix)

  @doc "The \"directories\" directly under `prefix`, each ending in `/`, sorted."
  @spec list_prefixes(t(), String.t()) :: {:ok, [String.t()]} | {:error, :unavailable}
  def list_prefixes({module, opts}, prefix), do: module.list_prefixes(opts, prefix)
end
