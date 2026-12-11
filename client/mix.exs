defmodule LowTelemetry.MixProject do
  use Mix.Project

  # A beta: options and the wire format may still change before 0.1.0.
  @version "0.1.0-beta.1"
  @source_url "https://github.com/rocket4ce/low_telemetry"

  def project do
    [
      app: :low_telemetry_client,
      version: @version,
      # The oldest Elixir among the apps that use it. `JSON` needs 1.18.
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      dialyzer: [plt_add_apps: [:ex_unit]],
      description: description(),
      package: package(),
      docs: docs()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {LowTelemetry.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:req, "~> 0.5"},
      # The real collector, to test against the thing itself.
      {:collector, path: "../collector", only: :test},
      {:stream_data, "~> 1.1", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    "A :logger handler that masks sensitive data and ships an app's logs to a " <>
      "low_telemetry collector, without ever slowing the app down. Beta."
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/client/CHANGELOG.md"
      },
      files: ~w(lib .formatter.exs mix.exs README.md README_es.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url: @source_url,
      source_url_pattern: "#{@source_url}/blob/client-v#{@version}/client/%{path}#L%{line}",
      extras: [
        "README.md",
        {"README_es.md", title: "README (español)"},
        "CHANGELOG.md",
        "LICENSE"
      ],
      before_closing_body_tag: &before_closing_body_tag/1
    ]
  end

  # The README draws its flow with Mermaid, which ExDoc does not render by itself.
  defp before_closing_body_tag(:html) do
    """
    <script defer src="https://cdn.jsdelivr.net/npm/mermaid@11.4.1/dist/mermaid.min.js"></script>
    <script>
      let initialized = false;

      window.addEventListener("exdoc:loaded", () => {
        if (!initialized) {
          mermaid.initialize({
            startOnLoad: false,
            theme: document.body.className.includes("dark") ? "dark" : "default"
          });
          initialized = true;
        }

        let id = 0;
        for (const codeEl of document.querySelectorAll("pre code.mermaid")) {
          const preEl = codeEl.parentElement;
          const graphDefinition = codeEl.textContent;
          const graphEl = document.createElement("div");
          const graphId = "mermaid-graph-" + id++;
          mermaid.render(graphId, graphDefinition).then(({svg, bindFunctions}) => {
            graphEl.innerHTML = svg;
            bindFunctions?.(graphEl);
            preEl.insertAdjacentElement("afterend", graphEl);
            preEl.remove();
          });
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(_format), do: ""
end
