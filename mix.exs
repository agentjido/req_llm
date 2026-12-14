defmodule ReqLLM.MixProject do
  use Mix.Project

  @version "2.0.0"
  @source_url "https://github.com/agentjido/req_llm"

  def project do
    [
      app: :req_llm,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_coverage: [tool: ExCoveralls, export: "cov", exclude: [:coverage]],
      dialyzer: [
        plt_add_apps: [:mix, :llm_db],
        exclude_paths: ["test/support"]
      ],
      package: package(),
      name: "ReqLLM",
      source_url: @source_url,
      homepage_url: @source_url,
      source_ref: "v#{@version}",
      docs: docs()
    ]
  end

  defp docs do
    guides = guide_groups()

    [
      main: "overview",
      extras:
        [
          {"README.md", title: "Overview", filename: "overview"},
          "CHANGELOG.md",
          "CONTRIBUTING.md"
        ] ++ Enum.flat_map(guides, &elem(&1, 1)),
      groups_for_extras:
        [Overview: ["README.md"]] ++
          guides ++
          [Changelog: ["CHANGELOG.md"], Contributing: ["CONTRIBUTING.md"]],
      groups_for_modules: module_groups()
    ]
  end

  defp guide_groups do
    [
      "Getting Started": [
        "guides/getting-started.md",
        "guides/compatibility.md",
        "guides/configuration.md",
        "guides/core-concepts.md",
        "guides/data-structures.md"
      ],
      Models: [
        "guides/model-specs.md",
        "guides/model-metadata.md",
        "guides/model-support.md"
      ],
      Operations: [
        "guides/image-generation.md",
        "guides/rerank.md",
        "guides/evaluation.md"
      ],
      Integrations: [
        "guides/host-integration.md",
        "guides/provider-native-integrations.md",
        "guides/telemetry.md",
        "guides/telemetry-contract.md",
        "guides/usage-and-billing.md",
        "guides/pricing-policy.md"
      ],
      Livebooks: [
        "guides/getting-started.livemd",
        "guides/image-generation.livemd",
        "guides/livebook-model-picker.livemd"
      ],
      "Development & Testing": [
        "guides/mix-tasks.md",
        "guides/v2-migration-audit.md",
        "guides/fixture-testing.md",
        "guides/adding_a_provider.md",
        "guides/provider-extension-decision.md"
      ],
      Providers: [
        "guides/anthropic.md",
        "guides/openai.md",
        "guides/google.md",
        "guides/azure.md",
        "guides/google_vertex.md",
        "guides/xai.md",
        "guides/groq.md",
        "guides/inference.md",
        "guides/openrouter.md",
        "guides/ollama.md",
        "guides/lmstudio.md",
        "guides/amazon_bedrock.md",
        "guides/cerebras.md",
        "guides/deepseek.md",
        "guides/stepfun.md",
        "guides/superlinked.md",
        "guides/fireworks_ai.md",
        "guides/meta.md",
        "guides/github_copilot.md",
        "guides/moonshot_ai.md",
        "guides/nearai.md",
        "guides/reflection.md",
        "guides/zenmux.md",
        "guides/zai.md",
        "guides/zai_coder.md"
      ]
    ]
  end

  defp module_groups do
    [
      "Top-Level API": [
        ReqLLM,
        ReqLLM.Cache,
        ReqLLM.Context,
        ReqLLM.Keys,
        ReqLLM.ModelHelpers,
        ~r/^ReqLLM\.Router\b/
      ],
      Operations: [
        ReqLLM.Generation,
        ReqLLM.Embedding,
        ReqLLM.Evaluation,
        ReqLLM.OCR,
        ReqLLM.Rerank,
        ReqLLM.Compaction,
        ~r/^ReqLLM\.(Batch|Images|Speech|Transcription|Video)\b/
      ],
      "Messages and Results": [
        ReqLLM.RerankResponse,
        ReqLLM.ProviderFileReference,
        ~r/^ReqLLM\.(Message|Response|Output)\b/
      ],
      "Tools and Schemas": [
        ReqLLM.Tool,
        ReqLLM.ToolCall,
        ReqLLM.ToolCallIdCompat,
        ReqLLM.ToolResult,
        ~r/^ReqLLM\.Schema\b/
      ],
      Streaming: ~r/^ReqLLM\.Stream/,
      "Usage and Pricing": [ReqLLM.PricingContext, ~r/^ReqLLM\.Usage\b/],
      Telemetry: ~r/^ReqLLM\.(OpenTelemetry|Telemetry)\b/,
      Livebook: ~r/^ReqLLM\.Kino\b/,
      "Provider Services": ~r/^ReqLLM\.(Bedrock|OpenAI)\./,
      "Provider Extension API": [ReqLLM.Providers, ReqLLM.ParamTransform, ~r/^ReqLLM\.Provider\b/],
      Providers: ~r/^ReqLLM\.Providers\./,
      HTTP: [ReqLLM.FinchRequestAdapter, ~r/^ReqLLM\.HTTP\./],
      "Testing and Diagnostics": [
        ReqLLM.Test,
        ReqLLM.Debug,
        ReqLLM.Doctor,
        ReqLLM.Error
      ],
      Compatibility: [ReqLLM.Migration, ~r/^ReqLLM\.Compatibility\./]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "req_llm.billing": :test,
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.github": :test
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "maintainer/lib", "test/support"]
  defp elixirc_paths(_), do: ["lib", "maintainer/lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {ReqLLM.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp llm_db_dependency do
    case System.get_env("LLMDB_CHECKOUT") do
      nil -> {:llm_db, ">= 2026.12.1 and < 2028.0.0"}
      path -> {:llm_db, path: path}
    end
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:nimble_options, "~> 1.2"},
      {:mime, "~> 2.0"},
      {:finch, "~> 0.24"},
      {:mint, ">= 1.12.1 and < 2.0.0"},
      {:goth, "~> 1.4", optional: true},
      {:ex_aws_auth, "~> 1.6", optional: true},
      {:server_sent_events, "~> 1.1.0"},
      {:splode, "~> 0.3.3"},
      {:telemetry, "~> 1.0"},
      {:websockex, "~> 0.5.1", optional: true},
      {:zoi, "~> 0.19.0 or ~> 0.20.0"},
      {:jsv, "~> 0.26 and >= 0.26.2"},
      llm_db_dependency(),
      {:kino, "~> 0.14", optional: true},
      {:dotenvy, "~> 1.2", optional: true},
      {:opentelemetry_api, "~> 1.5", only: :test},
      {:bandit, "~> 1.16.0", only: [:dev, :test], runtime: false},
      {:tidewave, "~> 0.9", only: :dev, runtime: false},
      {:ex_doc, "~> 0.40.4", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:excoveralls, "~> 0.18", only: [:dev, :test], runtime: false},
      {:plug, "~> 1.20", only: [:dev, :test], runtime: false},
      {:websock_adapter, "~> 0.7.0", only: [:dev, :test], runtime: false},
      {:git_ops, "~> 2.12", only: :dev, runtime: false},
      {:git_hooks, "~> 0.9", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      description: "Composable Elixir library for LLM interactions built on Finch",
      licenses: ["Apache-2.0"],
      maintainers: ["Mike Hostetler"],
      links: %{
        "Changelog" => "https://hexdocs.pm/req_llm/changelog.html",
        "Discord" => "https://agentjido.xyz/discord",
        "Documentation" => "https://hexdocs.pm/req_llm",
        "GitHub" => @source_url,
        "Website" => "https://agentjido.xyz"
      },
      files:
        ~w(lib maintainer/lib priv/deprecations.json mix.exs LICENSE README.md CHANGELOG.md CONTRIBUTING.md AGENTS.md usage-rules.md guides .formatter.exs)
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "git_hooks.install"],
      quality: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "dialyzer"
      ],
      q: ["quality"],
      docs: ["docs --formatter html --formatter markdown"],
      mc: ["req_llm.model_compat"],
      llm: ["req_llm.gen"]
    ]
  end
end
