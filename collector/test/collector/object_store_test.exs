defmodule Collector.ObjectStoreTest do
  @moduledoc """
  What every store must do. Runs against the local store always, and against a
  real S3-compatible bucket when `LT_TEST_S3_HOST` is set (see docker-compose).
  """

  use ExUnit.Case, async: true

  alias Collector.ObjectStore

  @moduletag :tmp_dir

  # Creates the test bucket; an existing one is fine.
  defp ensure_bucket({ObjectStore.S3, opts}) do
    {access_key_id, secret_access_key} = opts.credentials.()

    opts.bucket
    |> ExAws.S3.put_bucket(opts.region)
    |> ExAws.request(
      access_key_id: access_key_id,
      secret_access_key: secret_access_key,
      region: opts.region,
      host: opts.host,
      scheme: opts.scheme,
      port: opts.port,
      http_client: ExAws.Request.Req,
      json_codec: JSON
    )

    :ok
  end

  defp s3_store do
    scheme = System.get_env("LT_TEST_S3_SCHEME", "http://")

    store = s3_settings(scheme)
    ensure_bucket(store)
    store
  end

  defp s3_settings(scheme) do
    ObjectStore.S3.new(
      bucket: System.fetch_env!("LT_TEST_S3_BUCKET"),
      host: System.fetch_env!("LT_TEST_S3_HOST"),
      region: System.get_env("LT_TEST_S3_REGION", "us-east-1"),
      access_key_id: System.fetch_env!("LT_TEST_S3_ACCESS_KEY_ID"),
      secret_access_key: System.fetch_env!("LT_TEST_S3_SECRET_ACCESS_KEY"),
      scheme: scheme,
      port: String.to_integer(System.get_env("LT_TEST_S3_PORT", "9000"))
    )
  end

  stores = [local: false] ++ if(System.get_env("LT_TEST_S3_HOST"), do: [s3: true], else: [])

  for {kind, _remote?} <- stores do
    describe "#{kind} store" do
      setup %{tmp_dir: tmp_dir} do
        store =
          case unquote(kind) do
            :local -> ObjectStore.Local.new(Path.join(tmp_dir, "store"))
            :s3 -> s3_store()
          end

        # A prefix of its own, so runs against a shared bucket do not mix.
        %{
          store: store,
          base: "test-#{System.unique_integer([:positive])}-#{System.os_time(:millisecond)}/"
        }
      end

      test "returns what was put", %{store: store, base: base} do
        body = :crypto.strong_rand_bytes(10_000)

        assert ObjectStore.put(store, base <> "a/one.seg", body) == :ok
        assert ObjectStore.get(store, base <> "a/one.seg") == {:ok, body}
        assert {:ok, %{size: 10_000}} = ObjectStore.head(store, base <> "a/one.seg")
      end

      test "says when there is nothing", %{store: store, base: base} do
        assert ObjectStore.get(store, base <> "missing") == {:error, :not_found}
        assert ObjectStore.head(store, base <> "missing") == {:error, :not_found}
        assert ObjectStore.list(store, base) == {:ok, []}
        assert ObjectStore.list_prefixes(store, base) == {:ok, []}
      end

      test "uploads a file with its checksum", %{store: store, base: base, tmp_dir: tmp_dir} do
        path = Path.join(tmp_dir, "big.db")
        contents = :crypto.strong_rand_bytes(7_000_000)
        File.write!(path, contents)
        sha256 = :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)

        assert ObjectStore.put_file(store, base <> "archive/big.db", path, sha256) == :ok

        assert ObjectStore.head(store, base <> "archive/big.db") ==
                 {:ok, %{size: 7_000_000, sha256: sha256}}

        assert ObjectStore.get(store, base <> "archive/big.db") == {:ok, contents}
      end

      test "lists keys under a prefix, sorted", %{store: store, base: base} do
        for key <-
              ~w(j/app/d1/00000002-9.seg j/app/d1/00000001-5.seg j/app/d2/00000001-3.seg j/other/d1/00000001-1.seg) do
          :ok = ObjectStore.put(store, base <> key, "x")
        end

        assert ObjectStore.list(store, base <> "j/app/d1/") ==
                 {:ok, [base <> "j/app/d1/00000001-5.seg", base <> "j/app/d1/00000002-9.seg"]}

        assert {:ok, all} = ObjectStore.list(store, base)
        assert length(all) == 4
      end

      test "lists the directories under a prefix", %{store: store, base: base} do
        for key <- ~w(j/app/d1/1.seg j/app/d1/2.seg j/app/d2/1.seg j/other/d1/1.seg) do
          :ok = ObjectStore.put(store, base <> key, "x")
        end

        assert ObjectStore.list_prefixes(store, base <> "j/") ==
                 {:ok, [base <> "j/app/", base <> "j/other/"]}

        assert ObjectStore.list_prefixes(store, base <> "j/app/") ==
                 {:ok, [base <> "j/app/d1/", base <> "j/app/d2/"]}
      end

      test "lists more keys than fit in one page", %{store: store, base: base} do
        keys =
          for index <- 1..1_100, do: base <> "many/" <> String.pad_leading("#{index}", 5, "0")

        keys
        |> Task.async_stream(&ObjectStore.put(store, &1, "x"),
          max_concurrency: 16,
          timeout: 60_000
        )
        |> Enum.each(fn {:ok, :ok} -> :ok end)

        assert ObjectStore.list(store, base <> "many/") == {:ok, keys}
      end
    end
  end

  describe "an unreachable bucket" do
    @tag :capture_log
    test "is an error, not a crash" do
      store =
        ObjectStore.S3.new(
          bucket: "none",
          host: "127.0.0.1",
          region: "us-east-1",
          access_key_id: "x",
          secret_access_key: "y",
          scheme: "http://",
          port: 1
        )

      assert ObjectStore.put(store, "k", "v") == {:error, :unavailable}
      assert ObjectStore.get(store, "k") == {:error, :unavailable}
      assert ObjectStore.head(store, "k") == {:error, :unavailable}
      assert ObjectStore.list(store, "k") == {:error, :unavailable}
      assert ObjectStore.list_prefixes(store, "k") == {:error, :unavailable}
    end

    test "its credentials cannot be printed" do
      secret = "SECRET-" <> Base.encode16(:crypto.strong_rand_bytes(16))

      store =
        ObjectStore.S3.new(
          bucket: "b",
          host: "h",
          region: "r",
          access_key_id: "AKIA" <> secret,
          secret_access_key: secret
        )

      printed =
        inspect(store, limit: :infinity, structs: false) <>
          IO.iodata_to_binary(:io_lib.format("~p", [store]))

      refute printed =~ secret
    end
  end
end
