defmodule Rediscl.MixProject do
  use Mix.Project

  @version "1.4.2"

  def project do
    [
      app: :rediscl,
      version: @version,
      elixir: "~> 1.13",
      build_embedded: Mix.env() == :prod,
      start_permanent: Mix.env() == :prod,
      test_coverage: [tool: ExCoveralls],
      package: package(),
      docs: docs(),
      deps: deps(),
      aliases: disposable_test_aliases(),
      source_url: "https://github.com/akdilsiz/elixir-rediscl"
    ] ++ legacy_cli_options()
  end

  defp disposable_test_aliases do
    if Mix.env() == :test and System.get_env("CIRCLECI") == "true" and
         System.get_env("REDISCL_CI_DISPOSABLE") == "1" do
      [test: [&use_disposable_test_endpoint/1, "test"]]
    else
      []
    end
  end

  # The alias runs after Mix loads config and before it compiles Rediscl.Work.
  defp use_disposable_test_endpoint(_args) do
    Application.put_env(:rediscl, :host, String.to_charlist("127.0.0.1"), persistent: true)
    Application.put_env(:rediscl, :port, 6379, persistent: true)
  end

  @coverage_envs [
    coveralls: :test,
    "coveralls.circle": :test,
    "coveralls.detail": :test,
    "coveralls.post": :test,
    "coveralls.html": :test
  ]

  if Version.match?(System.version(), ">= 1.15.0") do
    def cli, do: [preferred_envs: @coverage_envs]
    defp legacy_cli_options, do: []
  else
    defp legacy_cli_options, do: [preferred_cli_env: @coverage_envs]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {Rediscl, []},
      extra_applications: [:logger]
    ]
  end

  defp docs do
    [
      main: "overview",
      extras: ["docs/overview.md", "docs/benchmarks.md"],
      source_ref: "v#{@version}"
    ]
  end

  defp package do
    [
      files: ["lib", "mix.exs", "README*", ".formatter.exs", "LICENSE*"],
      maintainers: ["Abdulkadir DILSIZ"],
      licenses: ["MIT"],
      description: "A minimal redis client with connection pooling",
      links: %{"GitHub" => "https://github.com/akdilsiz/elixir-rediscl"}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:poolboy, "~> 1.6 and >= 1.6.1", hex: :poolboy_continued},
      {:excoveralls, "~> 0.18.5", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.5", only: :dev},
      {:jason, "~> 1.4"}
    ]
  end
end
