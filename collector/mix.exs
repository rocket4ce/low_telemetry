defmodule Collector.MixProject do
  use Mix.Project

  # exqlite must always be built against SQLCipher, never its bundled plain
  # SQLite. Doing it here (and not in a README step) means there is no way to
  # compile this project into something that writes unencrypted databases.
  # `Collector.LogFile.assert_cipher!/0` checks the same thing again at boot.
  System.put_env("EXQLITE_USE_SYSTEM", "1")

  unless System.get_env("EXQLITE_SYSTEM_CFLAGS") && System.get_env("EXQLITE_SYSTEM_LDFLAGS") do
    {cflags, ldflags} =
      with pkg_config when is_binary(pkg_config) <- System.find_executable("pkg-config"),
           {cflags, 0} <-
             System.cmd(pkg_config, ["--cflags", "sqlcipher"], stderr_to_stdout: true),
           {ldflags, 0} <- System.cmd(pkg_config, ["--libs", "sqlcipher"], stderr_to_stdout: true) do
        {String.trim(cflags), String.trim(ldflags)}
      else
        # Debian/Ubuntu layout of libsqlcipher-dev. If SQLCipher is missing the
        # exqlite build fails on the header, which is the outcome we want.
        _ -> {"-I/usr/include/sqlcipher", "-lsqlcipher"}
      end

    System.put_env("EXQLITE_SYSTEM_CFLAGS", cflags)
    System.put_env("EXQLITE_SYSTEM_LDFLAGS", ldflags)
  end

  def project do
    [
      app: :collector,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      releases: [collector: [include_executables_for: [:unix]]],
      dialyzer: [plt_add_apps: [:mix, :ex_unit]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Collector.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:exqlite, "~> 0.30"},
      {:req, "~> 0.5"},
      {:ex_aws, "~> 2.5"},
      {:ex_aws_s3, "~> 2.5"},
      {:sweet_xml, "~> 0.7"},
      {:stream_data, "~> 1.1", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
