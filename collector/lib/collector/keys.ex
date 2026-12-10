defmodule Collector.Keys do
  @moduledoc """
  Keyring: master keys by id (`kid`) and the per-file keys derived from them.

  Master keys never leave this module. Callers get a zero-arity function that
  returns a derived key, so key material sits inside a closure and does not show
  up when a process state is inspected or printed in a crash report.

  Each database file and each journal day gets its own key:

      HKDF-SHA256(master[kid], info = "lt/<purpose>/v1/<app>/<date>")

  A leaked derived key therefore exposes a single file.
  """

  @enforce_keys [:active_kid, :kids, :derive]
  defstruct [:active_kid, :kids, :derive]

  @type kid :: String.t()
  @type key_fun :: (-> <<_::256>>)
  @type t :: %__MODULE__{
          active_kid: kid(),
          kids: [kid()],
          derive: (kid(), binary() -> {:ok, key_fun()} | :error)
        }

  @key_bytes 32
  @hash_bytes 32

  @doc """
  Builds a keyring from `%{kid => 32-byte master key}`.
  """
  @spec new(%{kid() => <<_::256>>}, kid()) :: t()
  def new(masters, active_kid) when is_map(masters) and is_map_key(masters, active_kid) do
    true = Enum.all?(masters, fn {_kid, key} -> byte_size(key) == @key_bytes end)

    %__MODULE__{
      active_kid: active_kid,
      kids: masters |> Map.keys() |> Enum.sort(),
      derive: fn kid, info ->
        case masters do
          %{^kid => master} -> {:ok, fn -> hkdf(master, info, @key_bytes) end}
          %{} -> :error
        end
      end
    }
  end

  @doc "Key of the SQLCipher database of `app` for `date`."
  @spec db_key(t(), kid(), String.t(), Date.t()) :: {:ok, key_fun()} | {:error, :unknown_kid}
  def db_key(%__MODULE__{} = keys, kid, app, %Date{} = date),
    do: derive(keys, kid, "lt/db/v1/#{app}/#{Date.to_iso8601(date)}")

  @doc "Key of the journal segments of `app` for `date`. Never equal to the database key."
  @spec journal_key(t(), kid(), String.t(), Date.t()) ::
          {:ok, key_fun()} | {:error, :unknown_kid}
  def journal_key(%__MODULE__{} = keys, kid, app, %Date{} = date),
    do: derive(keys, kid, "lt/journal/v1/#{app}/#{Date.to_iso8601(date)}")

  defp derive(%__MODULE__{derive: derive}, kid, info) do
    case derive.(kid, info) do
      {:ok, key_fun} -> {:ok, key_fun}
      :error -> {:error, :unknown_kid}
    end
  end

  @doc """
  HKDF with SHA-256 (RFC 5869). An empty salt means a salt of zeros, as in the
  RFC, which is also what `openssl kdf HKDF` does when no salt is given.
  """
  @spec hkdf(binary(), binary(), pos_integer(), binary()) :: binary()
  def hkdf(ikm, info, length, salt \\ <<>>)
      when is_binary(ikm) and is_binary(info) and length in 1..(255 * @hash_bytes)//1 do
    salt = if salt == <<>>, do: <<0::size(@hash_bytes)-unit(8)>>, else: salt
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    expand(prk, info, length, <<>>, <<>>, 1)
  end

  defp expand(_prk, _info, length, _previous, acc, _counter) when byte_size(acc) >= length,
    do: binary_part(acc, 0, length)

  defp expand(prk, info, length, previous, acc, counter) do
    block = :crypto.mac(:hmac, :sha256, prk, [previous, info, <<counter>>])
    expand(prk, info, length, block, acc <> block, counter + 1)
  end
end
