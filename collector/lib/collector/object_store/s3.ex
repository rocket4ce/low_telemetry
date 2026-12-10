defmodule Collector.ObjectStore.S3 do
  @moduledoc """
  An S3-compatible bucket (DigitalOcean Spaces, AWS S3, MinIO).

  The access keys are held in a closure, like the encryption keys, so they do
  not appear when the config is printed. Nothing is read from the global
  `:ex_aws` application environment: every request carries its own settings.
  """

  @behaviour Collector.ObjectStore

  alias ExAws.S3

  @type opts :: %{
          bucket: String.t(),
          host: String.t(),
          region: String.t(),
          scheme: String.t(),
          port: :inet.port_number(),
          credentials: (-> {access_key_id :: String.t(), secret_access_key :: String.t()})
        }

  @spec new(keyword()) :: Collector.ObjectStore.t()
  def new(settings) do
    access_key_id = Keyword.fetch!(settings, :access_key_id)
    secret_access_key = Keyword.fetch!(settings, :secret_access_key)
    scheme = Keyword.get(settings, :scheme, "https://")

    {__MODULE__,
     %{
       bucket: Keyword.fetch!(settings, :bucket),
       host: Keyword.fetch!(settings, :host),
       region: Keyword.fetch!(settings, :region),
       scheme: scheme,
       port: Keyword.get(settings, :port, if(scheme == "https://", do: 443, else: 80)),
       credentials: fn -> {access_key_id, secret_access_key} end
     }}
  end

  @impl true
  def put(opts, key, body) when is_binary(body) do
    case request(S3.put_object(opts.bucket, key, body), opts) do
      {:ok, _response} -> :ok
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @impl true
  def put_file(opts, key, path, sha256_hex) do
    operation =
      path
      |> S3.Upload.stream_file()
      |> S3.upload(opts.bucket, key, meta: [sha256: sha256_hex], max_concurrency: 2)

    case request(operation, opts) do
      {:ok, _response} -> :ok
      {:error, _reason} -> {:error, :unavailable}
    end
  catch
    # A failed part upload exits the uploading task.
    _kind, _reason -> {:error, :unavailable}
  end

  @impl true
  def get(opts, key) do
    case request(S3.get_object(opts.bucket, key), opts) do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, {:http_error, 404, _response}} -> {:error, :not_found}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @impl true
  def head(opts, key) do
    case request(S3.head_object(opts.bucket, key), opts) do
      {:ok, %{headers: headers}} ->
        headers = Map.new(headers, fn {name, value} -> {String.downcase(name), value} end)

        case Integer.parse(Map.get(headers, "content-length", "")) do
          {size, ""} -> {:ok, %{size: size, sha256: headers["x-amz-meta-sha256"]}}
          _other -> {:error, :unavailable}
        end

      {:error, {:http_error, 404, _response}} ->
        {:error, :not_found}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  @impl true
  def list(opts, prefix) do
    with {:ok, pages} <- pages(opts, [prefix: prefix], nil, []) do
      {:ok, pages |> Enum.flat_map(& &1.contents) |> Enum.map(& &1.key) |> Enum.sort()}
    end
  end

  @impl true
  def list_prefixes(opts, prefix) do
    with {:ok, pages} <- pages(opts, [prefix: prefix, delimiter: "/"], nil, []) do
      {:ok, pages |> Enum.flat_map(& &1.common_prefixes) |> Enum.map(& &1.prefix) |> Enum.sort()}
    end
  end

  defp pages(opts, query, continuation_token, acc) do
    query =
      if continuation_token, do: [continuation_token: continuation_token] ++ query, else: query

    case request(S3.list_objects_v2(opts.bucket, query), opts) do
      {:ok, %{body: %{is_truncated: "true", next_continuation_token: token} = page}}
      when token != "" ->
        pages(opts, Keyword.delete(query, :continuation_token), token, [page | acc])

      {:ok, %{body: page}} ->
        {:ok, Enum.reverse([page | acc])}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp request(operation, opts) do
    {access_key_id, secret_access_key} = opts.credentials.()

    ExAws.request(operation,
      access_key_id: access_key_id,
      secret_access_key: secret_access_key,
      region: opts.region,
      host: opts.host,
      scheme: opts.scheme,
      port: opts.port,
      http_client: ExAws.Request.Req,
      json_codec: JSON,
      retries: [max_attempts: 3, base_backoff_in_ms: 200, max_backoff_in_ms: 2_000]
    )
  end
end
