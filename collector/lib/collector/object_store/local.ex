defmodule Collector.ObjectStore.Local do
  @moduledoc """
  An object store in a local directory, for development and tests.

  It is not a backup: it lives on the same machine as the data it copies.
  """

  @behaviour Collector.ObjectStore

  @objects "objects"
  @meta "meta"

  @spec new(Path.t()) :: Collector.ObjectStore.t()
  def new(root), do: {__MODULE__, %{root: root}}

  @impl true
  def put(%{root: root}, key, body) when is_binary(body), do: write(object_path(root, key), body)

  @impl true
  def put_file(%{root: root}, key, path, sha256_hex) do
    target = object_path(root, key)

    with :ok <- File.mkdir_p(Path.dirname(target)),
         {:ok, _bytes} <- File.copy(path, target),
         :ok <- write(meta_path(root, key), sha256_hex) do
      :ok
    else
      _error -> {:error, :unavailable}
    end
  end

  @impl true
  def get(%{root: root}, key) do
    case File.read(object_path(root, key)) do
      {:ok, body} -> {:ok, body}
      {:error, :enoent} -> {:error, :not_found}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @impl true
  def head(%{root: root}, key) do
    case File.stat(object_path(root, key)) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        sha256 =
          case File.read(meta_path(root, key)) do
            {:ok, sha256} -> sha256
            {:error, _reason} -> nil
          end

        {:ok, %{size: size, sha256: sha256}}

      {:ok, _other} ->
        {:error, :not_found}

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  @impl true
  def list(%{root: root}, prefix) do
    base = Path.join(root, @objects)

    keys =
      [base, "**", "*"]
      |> Path.join()
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, base))
      |> Enum.filter(&String.starts_with?(&1, prefix))
      |> Enum.sort()

    {:ok, keys}
  end

  @impl true
  def list_prefixes(opts, prefix) do
    {:ok, keys} = list(opts, prefix)

    prefixes =
      for key <- keys,
          [directory, _rest] <- [
            String.split(String.replace_prefix(key, prefix, ""), "/", parts: 2)
          ],
          uniq: true,
          do: prefix <> directory <> "/"

    {:ok, Enum.sort(prefixes)}
  end

  defp object_path(root, key), do: Path.join([root, @objects, key])
  defp meta_path(root, key), do: Path.join([root, @meta, key])

  defp write(path, body) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, body) do
      :ok
    else
      _error -> {:error, :unavailable}
    end
  end
end
