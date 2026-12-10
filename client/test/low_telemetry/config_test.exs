defmodule LowTelemetry.ConfigTest do
  use ExUnit.Case, async: true

  alias LowTelemetry.Config

  @url "https://logs.example.cl/api/ingest"

  test "without url and token the client is off" do
    assert Config.load!([]) == :disabled
    assert Config.load!(url: nil, token: nil) == :disabled
    assert Config.load!(url: "", token: "", metadata: [:request_id]) == :disabled
  end

  test "a complete configuration" do
    config =
      Config.load!(
        url: @url,
        token: "t0ken",
        metadata: [:request_id, :client_ip],
        batch_size: 100
      )

    assert config.url == @url
    assert config.token.() == "t0ken"
    assert config.metadata == [:request_id, :client_ip]
    assert config.batch_size == 100
    assert config.flush_interval_ms == 1_000
    assert config.max_buffer == 10_000
    assert is_binary(config.host) and config.host != ""
  end

  test "sends request_id by default and nothing else of the app's metadata" do
    assert Config.load!(url: @url, token: "t").metadata == [:request_id]
  end

  describe "refuses to boot when" do
    test "only half of it is there" do
      assert_raise ArgumentError, ~r/has a url but no token/, fn -> Config.load!(url: @url) end
      assert_raise ArgumentError, ~r/has a token but no url/, fn -> Config.load!(token: "t") end

      assert_raise ArgumentError, ~r/has a url but no token/, fn ->
        Config.load!(url: @url, token: "")
      end
    end

    test "logs would travel without TLS" do
      for url <- ["http://logs.example.cl/api/ingest", "http://10.0.0.5:4000/api/ingest"] do
        assert_raise ArgumentError, ~r/must use https/, fn ->
          Config.load!(url: url, token: "t")
        end
      end

      for url <- ["logs.example.cl", "ftp://logs.example.cl", "https://"] do
        assert_raise ArgumentError, ~r/not a valid https URL/, fn ->
          Config.load!(url: url, token: "t")
        end
      end
    end

    test "all metadata is asked for" do
      assert_raise ArgumentError, ~r/metadata must be a list of atoms/, fn ->
        Config.load!(url: @url, token: "t", metadata: :all)
      end
    end

    test "a number makes no sense" do
      for setting <- [batch_size: 0, max_buffer: -1, flush_interval_ms: "1000"] do
        assert_raise ArgumentError, ~r/must be a positive integer/, fn ->
          Config.load!([url: @url, token: "t"] ++ [setting])
        end
      end
    end
  end

  test "plain http is allowed only towards this machine" do
    for url <- ["http://localhost:4000/api/ingest", "http://127.0.0.1:4000/api/ingest"] do
      assert %Config{url: ^url} = Config.load!(url: url, token: "t")
    end
  end

  test "the token cannot be printed with the config" do
    config = Config.load!(url: @url, token: "s3cr3t-t0ken-value")

    refute inspect(config, limit: :infinity, structs: false) =~ "s3cr3t-t0ken-value"
    refute IO.iodata_to_binary(:io_lib.format("~p", [config])) =~ "s3cr3t-t0ken-value"
  end
end
