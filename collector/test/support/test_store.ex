defmodule Collector.TestStore do
  @moduledoc """
  A local store that can misbehave on demand:

    * `:down` - every call fails, like an unreachable bucket;
    * `:truncating` - uploaded files arrive cut short, like a broken transfer.
  """

  @behaviour Collector.ObjectStore

  alias Collector.ObjectStore

  @doc "Wraps a local store. Returns the store and a function to set its mode."
  def new({ObjectStore.Local, %{root: _root}} = inner) do
    # An id of its own, so that a test can have several stores.
    spec = Supervisor.child_spec({Agent, fn -> :up end}, id: make_ref())
    mode = ExUnit.Callbacks.start_supervised!(spec)

    set = fn
      true -> Agent.update(mode, fn _ -> :up end)
      false -> Agent.update(mode, fn _ -> :down end)
      other when other in [:up, :down, :truncating] -> Agent.update(mode, fn _ -> other end)
    end

    {{__MODULE__, %{inner: inner, mode: mode}}, set}
  end

  @impl true
  def put(opts, key, body), do: unless_down(opts, &ObjectStore.put(&1, key, body))

  @impl true
  def put_file(opts, key, path, sha256) do
    unless_down(opts, fn inner ->
      with :ok <- ObjectStore.put_file(inner, key, path, sha256), do: maybe_truncate(opts, key)
    end)
  end

  defp maybe_truncate(%{inner: {ObjectStore.Local, %{root: root}}, mode: mode}, key) do
    if Agent.get(mode, & &1) == :truncating do
      stored = Path.join([root, "objects", key])
      File.write!(stored, binary_part(File.read!(stored), 0, 100))
    end

    :ok
  end

  @impl true
  def get(opts, key), do: unless_down(opts, &ObjectStore.get(&1, key))
  @impl true
  def head(opts, key), do: unless_down(opts, &ObjectStore.head(&1, key))
  @impl true
  def list(opts, prefix), do: unless_down(opts, &ObjectStore.list(&1, prefix))
  @impl true
  def list_prefixes(opts, prefix), do: unless_down(opts, &ObjectStore.list_prefixes(&1, prefix))

  defp unless_down(%{inner: inner, mode: mode}, fun) do
    if Agent.get(mode, & &1) == :down, do: {:error, :unavailable}, else: fun.(inner)
  end
end
