defmodule Collector.Config do
  @moduledoc """
  The collector's configuration, parsed and validated once at boot.

  `from_env!/1` is the only way in from the outside world. Anything wrong with
  a key, a token or a path stops the boot, so the rest of the code can trust
  every field. Error messages name the variable and the entry, never its value.
  """

  alias Collector.{Keys, ObjectStore}

  @enforce_keys [
    :data_dir,
    :ip,
    :port,
    :keys,
    :tokens,
    :object_store,
    :retention_days,
    :journal_interval_ms
  ]
  defstruct [
    :data_dir,
    :ip,
    :port,
    :keys,
    :tokens,
    :object_store,
    :retention_days,
    :journal_interval_ms,
    now_us: &__MODULE__.system_now_us/0,
    limits: %{
      max_body_bytes: 5_000_000,
      max_inflated_bytes: 32_000_000,
      max_lines: 5_000,
      max_msg_bytes: 32_768,
      max_meta_bytes: 16_384
    }
  ]

  @type slug :: String.t()
  @type t :: %__MODULE__{
          data_dir: Path.t(),
          ip: :inet.ip_address(),
          port: :inet.port_number(),
          keys: Keys.t(),
          tokens: [{sha256 :: <<_::256>>, slug()}, ...],
          object_store: ObjectStore.t(),
          retention_days: pos_integer(),
          journal_interval_ms: pos_integer(),
          now_us: (-> integer()),
          limits: %{atom() => pos_integer()}
        }

  @slug ~r/\A[a-z0-9_]{1,40}\z/
  @kid ~r/\A[a-z0-9]{1,16}\z/

  @doc """
  Builds the config from environment variables (`System.get_env/0`).

    * `LT_KEYS` - `kid:base64,...`, each a 32-byte master key
    * `LT_ACTIVE_KID` - the key used for new files
    * `LT_TOKEN_HASHES` - `slug:sha256hex,...`; a slug may have several tokens
    * `LT_DATA_DIR` - absolute path of the data volume
    * `LT_S3_BUCKET`, `LT_S3_HOST`, `LT_S3_REGION`, `LT_S3_ACCESS_KEY_ID`,
      `LT_S3_SECRET_ACCESS_KEY` - the bucket for the journal and the archive
    * `LT_LOCAL_STORE_DIR` - instead of the bucket, a local directory
      (development only: it is no protection against losing the disk)
    * `LT_BIND` (127.0.0.1), `PORT` (4000)
    * `LT_RETENTION_DAYS` (14), `LT_JOURNAL_INTERVAL_MS` (10000)
  """
  @spec from_env!(%{optional(String.t()) => String.t()}) :: t()
  def from_env!(env) when is_map(env) do
    masters = parse_keys!(required!(env, "LT_KEYS"))
    active_kid = required!(env, "LT_ACTIVE_KID")

    is_map_key(masters, active_kid) ||
      invalid!("LT_ACTIVE_KID", "names a key that is not in LT_KEYS")

    data_dir = required!(env, "LT_DATA_DIR")
    Path.type(data_dir) == :absolute || invalid!("LT_DATA_DIR", "must be an absolute path")

    %__MODULE__{
      data_dir: data_dir,
      ip: parse_ip!(Map.get(env, "LT_BIND", "127.0.0.1")),
      port: integer!(env, "PORT", 4000, 0..65_535),
      keys: Keys.new(masters, active_kid),
      tokens: parse_token_hashes!(required!(env, "LT_TOKEN_HASHES")),
      object_store: object_store!(env),
      retention_days: integer!(env, "LT_RETENTION_DAYS", 14, 1..3650),
      journal_interval_ms: integer!(env, "LT_JOURNAL_INTERVAL_MS", 10_000, 100..3_600_000)
    }
  end

  @doc "The slugs that have at least one token."
  @spec apps(t()) :: [slug()]
  def apps(%__MODULE__{tokens: tokens}),
    do: tokens |> Enum.map(fn {_hash, slug} -> slug end) |> Enum.uniq() |> Enum.sort()

  @doc "Current UTC date according to the config's clock."
  @spec today(t()) :: Date.t()
  def today(%__MODULE__{now_us: now_us}),
    do: now_us.() |> DateTime.from_unix!(:microsecond) |> DateTime.to_date()

  @doc false
  @spec system_now_us() :: integer()
  def system_now_us, do: System.os_time(:microsecond)

  @spec valid_slug?(term()) :: boolean()
  def valid_slug?(slug), do: is_binary(slug) and Regex.match?(@slug, slug)

  @spec valid_kid?(term()) :: boolean()
  def valid_kid?(kid), do: is_binary(kid) and Regex.match?(@kid, kid)

  defp object_store!(env) do
    cond do
      Map.get(env, "LT_S3_BUCKET", "") != "" -> s3_store!(env)
      Map.get(env, "LT_LOCAL_STORE_DIR", "") != "" -> local_store!(env)
      true -> invalid!("LT_S3_BUCKET", "is required (or LT_LOCAL_STORE_DIR in development)")
    end
  end

  defp s3_store!(env) do
    scheme = Map.get(env, "LT_S3_SCHEME", "https://")
    scheme in ["https://", "http://"] || invalid!("LT_S3_SCHEME", "must be https:// or http://")
    default_port = if scheme == "https://", do: 443, else: 80

    ObjectStore.S3.new(
      bucket: required!(env, "LT_S3_BUCKET"),
      host: required!(env, "LT_S3_HOST"),
      region: required!(env, "LT_S3_REGION"),
      access_key_id: required!(env, "LT_S3_ACCESS_KEY_ID"),
      secret_access_key: required!(env, "LT_S3_SECRET_ACCESS_KEY"),
      scheme: scheme,
      port: integer!(env, "LT_S3_PORT", default_port, 1..65_535)
    )
  end

  defp local_store!(env) do
    directory = required!(env, "LT_LOCAL_STORE_DIR")

    Path.type(directory) == :absolute ||
      invalid!("LT_LOCAL_STORE_DIR", "must be an absolute path")

    ObjectStore.Local.new(directory)
  end

  defp parse_keys!(value) do
    value
    |> entries!("LT_KEYS")
    |> Enum.reduce(%{}, fn {kid, encoded}, masters ->
      valid_kid?(kid) || invalid!("LT_KEYS", "has a key id that is not [a-z0-9]{1,16}")
      is_map_key(masters, kid) && invalid!("LT_KEYS", "repeats the key id #{kid}")

      case Base.decode64(encoded) do
        {:ok, <<key::binary-size(32)>>} -> Map.put(masters, kid, key)
        _other -> invalid!("LT_KEYS", "key #{kid} is not 32 bytes in base64")
      end
    end)
  end

  defp parse_token_hashes!(value) do
    tokens =
      value
      |> entries!("LT_TOKEN_HASHES")
      |> Enum.map(fn {slug, hex} ->
        valid_slug?(slug) || invalid!("LT_TOKEN_HASHES", "has a slug that is not [a-z0-9_]{1,40}")

        case Base.decode16(hex, case: :lower) do
          {:ok, <<hash::binary-size(32)>>} ->
            {hash, slug}

          _other ->
            invalid!("LT_TOKEN_HASHES", "hash of #{slug} is not a lowercase sha256 in hex")
        end
      end)

    hashes = Enum.map(tokens, fn {hash, _slug} -> hash end)

    hashes == Enum.uniq(hashes) ||
      invalid!("LT_TOKEN_HASHES", "has the same token hash more than once")

    tokens
  end

  # "a:b,c:d" -> [{"a", "b"}, {"c", "d"}]
  defp entries!(value, name) do
    entries =
      for entry <- String.split(value, ",", trim: true) do
        case String.split(String.trim(entry), ":", parts: 2) do
          [left, right] when left != "" and right != "" -> {left, right}
          _other -> invalid!(name, "must look like name:value,name:value")
        end
      end

    entries == [] && invalid!(name, "is empty")
    entries
  end

  defp parse_ip!(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, ip} -> ip
      {:error, _reason} -> invalid!("LT_BIND", "is not an IP address")
    end
  end

  defp integer!(env, name, default, range) do
    with {:ok, value} <- Map.fetch(env, name),
         {integer, ""} <- Integer.parse(value),
         true <- integer in range do
      integer
    else
      :error when not is_map_key(env, name) -> default
      _other -> invalid!(name, "must be an integer in #{inspect(range)}")
    end
  end

  defp required!(env, name) do
    case env do
      %{^name => value} when value != "" -> value
      %{} -> invalid!(name, "is required")
    end
  end

  @spec invalid!(String.t(), String.t()) :: no_return()
  defp invalid!(name, problem), do: raise(ArgumentError, "#{name} #{problem}")
end
