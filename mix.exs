defmodule LiveMap.MixProject do
  use Mix.Project

  @source_url "https://github.com/sntran/live_map"
  @version File.read!("VERSION") |> String.trim()

  def project do
    [
      app: :live_map,
      version: @version,
      elixir: "~> 1.16",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      escript: escript(),
      description: description(),
      package: package(),
      deps: deps(),
      docs: docs(),
      test_coverage: [
        summary: [threshold: 95],
        ignore_modules: [
          LiveMap.CLI,
          LiveMapTestApp,
          LiveMapTestApp.Application,
          LiveMapTestApp.Endpoint,
          LiveMapTestApp.Router,
          LiveMapTestApp.Router.Helpers
        ]
      ]
    ]
  end

  defp description do
    """
    LiveMap is a Phoenix LiveView component for interactive map with
    dynamic data.
    """
  end

  defp package do
    [
      name: :live_map,
      files: [
        "lib",
        "mix.exs",
        "README.md",
        "LICENSE.md",
        "VERSION"
      ],
      maintainers: ["Trần Nguyễn Sơn"],
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      # A virtual machine with its own `:http_client` needs no HTTP client of
      # Erlang/OTP.
      extra_applications: [:crypto, :logger, inets: :optional, ssl: :optional],
      mod: {LiveMap.Application, []}
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp escript do
    [main_module: LiveMap.CLI]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:phoenix, ">= 1.8.0 and < 2.0.0", optional: true},
      {:phoenix_live_view, ">= 1.1.0 and < 2.0.0"},
      {:jason, "~> 1.4"},

      # Test/dev deps
      {:plug_cowboy, "~> 2.8", only: :test},
      {:floki, "~> 0.38.0", only: :test},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:stream_data, "~> 1.3", only: :test},

      # Docs deps
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "LiveMap",
      source_url: @source_url,
      extras: ["README.md"]
    ]
  end
end
