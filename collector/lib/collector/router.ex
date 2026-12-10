defmodule Collector.Router do
  @moduledoc """
  The HTTP surface: `POST /api/ingest` and `GET /healthz`.

  A request is tied to an app by its bearer token and by nothing else. The
  collector only knows the SHA-256 of each token, and the app slug comes from
  the config, never from the request.
  """

  @behaviour Plug

  import Plug.Conn

  alias Collector.{Config, Ingest, SafeLog, Writer}

  @impl true
  def init(%Config{} = config), do: config

  @impl true
  def call(%Plug.Conn{method: "POST", path_info: ["api", "ingest"]} = conn, config) do
    case authenticate(conn, config) do
      {:ok, app} -> ingest(conn, config, app)
      :error -> conn |> put_resp_header("www-authenticate", "Bearer") |> send_resp(401, "")
    end
  catch
    kind, reason ->
      SafeLog.failure("ingest crashed", kind, reason, __STACKTRACE__)
      send_resp(conn, 500, "")
  end

  def call(%Plug.Conn{method: "GET", path_info: ["healthz"]} = conn, _config),
    do: send_resp(conn, 200, "ok")

  def call(conn, _config), do: send_resp(conn, 404, "")

  defp authenticate(conn, %Config{tokens: tokens}) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         presented = :crypto.hash(:sha256, token),
         {_hash, app} <-
           Enum.find(tokens, fn {hash, _app} -> Plug.Crypto.secure_compare(hash, presented) end) do
      {:ok, app}
    else
      _other -> :error
    end
  end

  defp ingest(conn, %Config{limits: limits} = config, app) do
    with {:ok, encoding} <- content_encoding(conn),
         {:ok, body, conn} <- read_whole_body(conn, limits.max_body_bytes),
         {:ok, entries, rejected} <- Ingest.parse(body, encoding, limits),
         :ok <- write(config, app, entries, rejected) do
      if rejected == 0 do
        send_resp(conn, 204, "")
      else
        json(conn, 200, %{accepted: length(entries), rejected: rejected})
      end
    else
      {:error, :unsupported_encoding} -> send_resp(conn, 415, "")
      {:error, reason} when reason in [:too_large, :too_many_lines] -> send_resp(conn, 413, "")
      {:error, {:all_rejected, rejected}} -> json(conn, 400, %{accepted: 0, rejected: rejected})
      {:error, :unavailable} -> send_resp(conn, 503, "")
      {:error, _reason} -> send_resp(conn, 400, "")
    end
  end

  defp content_encoding(conn) do
    case get_req_header(conn, "content-encoding") do
      [] -> {:ok, :identity}
      ["identity"] -> {:ok, :identity}
      ["gzip"] -> {:ok, :gzip}
      _other -> {:error, :unsupported_encoding}
    end
  end

  defp read_whole_body(conn, max_bytes) do
    case read_body(conn, length: max_bytes, read_length: 1_000_000, read_timeout: 15_000) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _partial, _conn} -> {:error, :too_large}
      {:error, _reason} -> {:error, :bad_body}
    end
  end

  defp write(_config, _app, [], 0), do: :ok
  defp write(_config, _app, [], rejected), do: {:error, {:all_rejected, rejected}}

  defp write(config, app, entries, _rejected), do: Writer.write(config, app, entries)

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
