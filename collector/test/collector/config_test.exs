defmodule Collector.ConfigTest do
  use ExUnit.Case, async: true

  alias Collector.{Config, Keys, ObjectStore, Secrets}

  defp env(overrides \\ %{}) do
    %{keys_entry: k1} = Secrets.new_key("k1")
    %{keys_entry: k2} = Secrets.new_key("k2")
    %{hash_entry: core} = Secrets.new_token("shop")
    %{hash_entry: bomberos} = Secrets.new_token("backoffice")

    Map.merge(
      %{
        "LT_KEYS" => "#{k1},#{k2}",
        "LT_ACTIVE_KID" => "k2",
        "LT_TOKEN_HASHES" => "#{core},#{bomberos}",
        "LT_DATA_DIR" => "/data/logs",
        "LT_LOCAL_STORE_DIR" => "/data/store"
      },
      overrides
    )
  end

  test "parses a complete environment" do
    config = Config.from_env!(env(%{"PORT" => "4100", "LT_BIND" => "0.0.0.0"}))

    assert config.data_dir == "/data/logs"
    assert config.ip == {0, 0, 0, 0}
    assert config.port == 4100
    assert %Keys{active_kid: "k2", kids: ["k1", "k2"]} = config.keys
    assert Config.apps(config) == ["backoffice", "shop"]
    assert config.retention_days == 14
    assert config.journal_interval_ms == 10_000
  end

  test "defaults to loopback" do
    assert Config.from_env!(env()).ip == {127, 0, 0, 1}
  end

  test "a slug may have several tokens, so one can be replaced without downtime" do
    %{hash_entry: second} = Secrets.new_token("shop")
    environment = env()
    environment = Map.update!(environment, "LT_TOKEN_HASHES", &(&1 <> "," <> second))

    config = Config.from_env!(environment)

    assert length(config.tokens) == 3
    assert Config.apps(config) == ["backoffice", "shop"]
  end

  test "generated tokens authenticate against their hash entry" do
    %{token: token, hash_entry: entry} = Secrets.new_token("shop")
    config = Config.from_env!(env(%{"LT_TOKEN_HASHES" => entry}))

    assert config.tokens == [{:crypto.hash(:sha256, token), "shop"}]
  end

  describe "refuses to boot when" do
    for name <- ~w(LT_KEYS LT_ACTIVE_KID LT_TOKEN_HASHES LT_DATA_DIR) do
      test "#{name} is missing" do
        assert_raise ArgumentError, ~r/#{unquote(name)} is required/, fn ->
          Config.from_env!(Map.delete(env(), unquote(name)))
        end
      end
    end

    test "a master key is not 32 bytes" do
      short = Base.encode64(:crypto.strong_rand_bytes(16))

      assert_raise ArgumentError, ~r/LT_KEYS key k1 is not 32 bytes/, fn ->
        Config.from_env!(env(%{"LT_KEYS" => "k1:#{short}", "LT_ACTIVE_KID" => "k1"}))
      end
    end

    test "a key id repeats" do
      %{keys_entry: first} = Secrets.new_key("k1")
      %{keys_entry: second} = Secrets.new_key("k1")

      assert_raise ArgumentError, ~r/repeats the key id k1/, fn ->
        Config.from_env!(env(%{"LT_KEYS" => "#{first},#{second}", "LT_ACTIVE_KID" => "k1"}))
      end
    end

    test "the active key id is not in the keyring" do
      assert_raise ArgumentError, ~r/LT_ACTIVE_KID names a key that is not in LT_KEYS/, fn ->
        Config.from_env!(env(%{"LT_ACTIVE_KID" => "k9"}))
      end
    end

    test "a slug could escape the data directory" do
      hash = Base.encode16(:crypto.hash(:sha256, "x"), case: :lower)

      for slug <- ["../etc", "a/b", "A", "", "a.b", String.duplicate("a", 41)] do
        assert_raise ArgumentError, ~r/LT_TOKEN_HASHES/, fn ->
          Config.from_env!(env(%{"LT_TOKEN_HASHES" => "#{slug}:#{hash}"}))
        end
      end
    end

    test "a token hash is not a sha256" do
      assert_raise ArgumentError, ~r/hash of shop is not a lowercase sha256/, fn ->
        Config.from_env!(env(%{"LT_TOKEN_HASHES" => "shop:abc123"}))
      end
    end

    test "two apps share a token" do
      hash = Base.encode16(:crypto.hash(:sha256, "same"), case: :lower)

      assert_raise ArgumentError, ~r/same token hash more than once/, fn ->
        Config.from_env!(env(%{"LT_TOKEN_HASHES" => "shop:#{hash},backoffice:#{hash}"}))
      end
    end

    test "the data directory is relative" do
      assert_raise ArgumentError, ~r/LT_DATA_DIR must be an absolute path/, fn ->
        Config.from_env!(env(%{"LT_DATA_DIR" => "data"}))
      end
    end

    test "a number is out of range" do
      for {name, value} <- [{"PORT", "70000"}, {"LT_RETENTION_DAYS", "0"}, {"PORT", "abc"}] do
        assert_raise ArgumentError, ~r/#{name} must be an integer/, fn ->
          Config.from_env!(env(%{name => value}))
        end
      end
    end
  end

  describe "the object store" do
    @s3 %{
      "LT_S3_BUCKET" => "my-logs",
      "LT_S3_HOST" => "sfo3.digitaloceanspaces.com",
      "LT_S3_REGION" => "sfo3",
      "LT_S3_ACCESS_KEY_ID" => "DO00EXAMPLEKEYID",
      "LT_S3_SECRET_ACCESS_KEY" => "example-secret-access-key-value"
    }

    defp s3_env(overrides \\ %{}),
      do: env() |> Map.delete("LT_LOCAL_STORE_DIR") |> Map.merge(@s3) |> Map.merge(overrides)

    test "is an S3 bucket over HTTPS" do
      assert {ObjectStore.S3, store} = Config.from_env!(s3_env()).object_store

      assert %{bucket: "my-logs", host: "sfo3.digitaloceanspaces.com", region: "sfo3"} = store
      assert %{scheme: "https://", port: 443} = store
      assert store.credentials.() == {"DO00EXAMPLEKEYID", "example-secret-access-key-value"}
    end

    test "wins over a local directory when both are set" do
      config = Config.from_env!(s3_env(%{"LT_LOCAL_STORE_DIR" => "/data/store"}))
      assert {ObjectStore.S3, _store} = config.object_store
    end

    test "can be a local directory in development" do
      assert Config.from_env!(env()).object_store ==
               ObjectStore.Local.new("/data/store")
    end

    test "is required" do
      assert_raise ArgumentError, ~r/LT_S3_BUCKET is required/, fn ->
        Config.from_env!(Map.delete(env(), "LT_LOCAL_STORE_DIR"))
      end
    end

    test "needs every S3 setting" do
      for name <- Map.keys(@s3) -- ["LT_S3_BUCKET"] do
        assert_raise ArgumentError, ~r/#{name} is required/, fn ->
          Config.from_env!(Map.delete(s3_env(), name))
        end
      end
    end

    test "only speaks http or https" do
      assert_raise ArgumentError, ~r/LT_S3_SCHEME must be/, fn ->
        Config.from_env!(s3_env(%{"LT_S3_SCHEME" => "ftp://"}))
      end
    end

    test "keeps its secret out of the printed config" do
      printed = inspect(Config.from_env!(s3_env()), limit: :infinity, structs: false)

      refute printed =~ "example-secret-access-key-value"
      refute printed =~ "DO00EXAMPLEKEYID"
    end
  end

  test "error messages never repeat a secret" do
    secret = Base.encode64(:crypto.strong_rand_bytes(31))

    error =
      assert_raise ArgumentError, fn ->
        Config.from_env!(env(%{"LT_KEYS" => "k1:#{secret}", "LT_ACTIVE_KID" => "k1"}))
      end

    refute error.message =~ secret
  end
end
