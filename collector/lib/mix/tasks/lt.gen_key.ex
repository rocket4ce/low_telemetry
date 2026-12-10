defmodule Mix.Tasks.Lt.GenKey do
  @shortdoc "Generates a master encryption key"
  @moduledoc """
  Generates a master encryption key.

      mix lt.gen_key k1

  Prints the entry to append to the collector's `LT_KEYS`. Keep an offline copy:
  without the master key the logs encrypted under it cannot be read by anyone.
  """

  use Mix.Task

  @impl true
  def run([kid]) do
    %{keys_entry: keys_entry} = Collector.Secrets.new_key(kid)

    Mix.shell().info("""
    Append to the collector's LT_KEYS, and set LT_ACTIVE_KID=#{kid} to start using it:
      #{keys_entry}

    Store an offline copy now. Losing this key loses every log encrypted under it.
    """)
  end

  def run(_args), do: Mix.raise("usage: mix lt.gen_key <kid>")
end
