defmodule Mix.Tasks.Lt.GenToken do
  @shortdoc "Generates an ingest token for an app"
  @moduledoc """
  Generates an ingest token for an app.

      mix lt.gen_token shop

  Prints the token (shown this one time; it goes in the app as `LT_TOKEN`) and
  the entry to append to the collector's `LT_TOKEN_HASHES`.
  """

  use Mix.Task

  @impl true
  def run([slug]) do
    %{token: token, hash_entry: hash_entry} = Collector.Secrets.new_token(slug)

    Mix.shell().info("""
    LT_TOKEN for #{slug} (set it in the app, it is not shown again):
      #{token}

    Append to the collector's LT_TOKEN_HASHES:
      #{hash_entry}
    """)
  end

  def run(_args), do: Mix.raise("usage: mix lt.gen_token <slug>")
end
