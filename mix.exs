defmodule ReqLLM.MixProject do
  use Mix.Project

  @version "1.34.0"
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
      # Test coverage
      test_coverage: [tool: ExCoveralls, export: "cov", exclude: [:coverage]],

      # Dialyzer configuration
      dialyzer: [
        plt_add_apps: [:mix, :llm_db],
        exclude_paths: ["test/support"]
      ],

      # Package
      package: package(),

      # Documentation
      name: "ReqLLM",
      source_url: @source_url,
      homepage_url: @source_url,
      source_ref: "v#{@version}",
      docs: [
        main: "overview",
        extras: [
          {"README.md", title: "Overview", filename: "overview"},
          "COMPATIBILITY.md",
          "CHANGELOG.md",
          "CONTRIBUTING.md",
          "guides/getting-started.md",
          "guides/configuration.md",
          "guides/telemetry.md",
          "guides/telemetry-contract.md",
          "guides/core-concepts.md",
          "guides/data-structures.md",
          "guides/host-integration.md",
          "guides/provider-native-integrations.md",
          "guides/pricing-policy.md",
          "guides/model-specs.md",
          "guides/usage-and-billing.md",
          "guides/image-generation.md",
          "guides/rerank.md",
          "guides/evaluation.md",
          "guides/model-metadata.md",
          "guides/model-support.md",
          "guides/v2-migration-audit.md",
          "guides/streaming-migration.md",
          "guides/openai-devday-news.md",
          "guides/openai-devday-rollout.md",
          "guides/getting-started.livemd",
          "guides/image-generation.livemd",
          "guides/livebook-model-picker.livemd",
          "guides/mix-tasks.md",
          "guides/fixture-testing.md",
          "guides/adding_a_provider.md",
          "guides/provider-extension-decision.md",
          "guides/anthropic.md",
          "guides/aiapi_network.md",
          "guides/atmorouter.md",
          "guides/openai.md",
          "guides/google.md",
          "guides/azure.md",
          "guides/google_vertex.md",
          "guides/xai.md",
          "guides/groq.md",
          "guides/haryai.md",
          "guides/inference.md",
          "guides/openrouter.md",
          "guides/ollama.md",
          "guides/lmstudio.md",
          "guides/amazon_bedrock.md",
          "guides/cerebras.md",
          "guides/deepseek.md",
          "guides/stepfun.md",
          "guides/straitly.md",
          "guides/superlinked.md",
          "guides/telnyx.md",
          "guides/trustedrouter.md",
          "guides/fireworks_ai.md",
          "guides/meta.md",
          "guides/github_copilot.md",
          "guides/moonshot_ai.md",
          "guides/nearai.md",
          "guides/reflection.md",
          "guides/zenmux.md",
          "guides/zai.md",
          "guides/zai_coder.md"
        ],
        groups_for_extras: [
          Overview: [
            "README.md",
            "COMPATIBILITY.md"
          ],
          Guides: [
            "guides/getting-started.md",
            "guides/configuration.md",
            "guides/telemetry.md",
            "guides/telemetry-contract.md",
            "guides/core-concepts.md",
            "guides/data-structures.md",
            "guides/host-integration.md",
            "guides/provider-native-integrations.md",
            "guides/pricing-policy.md",
            "guides/model-specs.md",
            "guides/usage-and-billing.md",
            "guides/image-generation.md",
            "guides/rerank.md",
            "guides/evaluation.md",
            "guides/model-metadata.md",
            "guides/model-support.md",
            "guides/v2-migration-audit.md",
            "guides/streaming-migration.md"
          ],
          "Release Reviews": [
            "guides/openai-devday-news.md",
            "guides/openai-devday-rollout.md"
          ],
          Livebooks: [
            "guides/getting-started.livemd",
            "guides/image-generation.livemd",
            "guides/livebook-model-picker.livemd"
          ],
          "Development & Testing": [
            "guides/mix-tasks.md",
            "guides/fixture-testing.md",
            "guides/adding_a_provider.md",
            "guides/provider-extension-decision.md"
          ],
          Providers: [
            "guides/anthropic.md",
            "guides/aiapi_network.md",
            "guides/atmorouter.md",
            "guides/openai.md",
            "guides/google.md",
            "guides/azure.md",
            "guides/google_vertex.md",
            "guides/xai.md",
            "guides/groq.md",
            "guides/haryai.md",
            "guides/inference.md",
            "guides/openrouter.md",
            "guides/ollama.md",
            "guides/lmstudio.md",
            "guides/amazon_bedrock.md",
            "guides/cerebras.md",
            "guides/deepseek.md",
            "guides/stepfun.md",
            "guides/straitly.md",
            "guides/superlinked.md",
            "guides/telnyx.md",
            "guides/trustedrouter.md",
            "guides/fireworks_ai.md",
            "guides/meta.md",
            "guides/github_copilot.md",
            "guides/moonshot_ai.md",
            "guides/nearai.md",
            "guides/reflection.md",
            "guides/zenmux.md",
            "guides/zai.md",
            "guides/zai_coder.md"
          ],
          Changelog: ["CHANGELOG.md"],
          Contributing: ["CONTRIBUTING.md"]
        ],
        groups_for_modules: [
          "Top-Level API": [
            ReqLLM,
            ReqLLM.Images,
            ReqLLM.Context,
            ReqLLM.Schema,
            ReqLLM.Router,
            ReqLLM.Router.Request
          ],
          Operations: [
            ReqLLM.Batch,
            ReqLLM.Batch.Adapter,
            ReqLLM.Batch.Job,
            ReqLLM.Cache,
            ReqLLM.Compaction,
            ReqLLM.Evaluation,
            ReqLLM.OCR,
            ReqLLM.Output,
            ReqLLM.Output.Result,
            ReqLLM.Rerank,
            ReqLLM.RerankResponse,
            ReqLLM.Video,
            ReqLLM.Video.File,
            ReqLLM.Video.Task
          ],
          Utilities: [
            ReqLLM.ModelHelpers,
            ReqLLM.Model.Metadata,
            ReqLLM.Metadata,
            ReqLLM.Telemetry,
            ReqLLM.Telemetry.OpenTelemetry,
            ReqLLM.OpenTelemetry,
            ReqLLM.OpenTelemetry.Adapter,
            ReqLLM.OpenTelemetry.OTelAdapter,
            ReqLLM.Capability,
            ReqLLM.Keys,
            ReqLLM.Usage,
            ReqLLM.Error,
            ReqLLM.Debug,
            ReqLLM.ParamTransform,
            ReqLLM.Migration,
            ReqLLM.Doctor,
            ReqLLM.FinchRequestAdapter,
            ReqLLM.ToolCallIdCompat,
            ReqLLM.Telemetry.RequestOptions,
            ReqLLM.Telemetry.RequestSource,
            ~r/ReqLLM\.OpenTelemetry\..*/,
            ~r/ReqLLM\.Schema\.EvictionStrategy.*/
          ],
          Errors: ~r/ReqLLM\.Error\..*/,
          Livebook: [
            ReqLLM.Kino,
            ReqLLM.Kino.ModelPicker,
            ReqLLM.Kino.Prompt,
            ReqLLM.Kino.Image,
            ReqLLM.Kino.Comparison
          ],
          "Data Structures": [
            ReqLLM.Message,
            ReqLLM.Message.ContentPart,
            ReqLLM.Message.ReasoningDetails,
            ReqLLM.Response,
            ReqLLM.Response.Stream,
            ReqLLM.StreamResponse,
            ReqLLM.StreamResponse.MetadataHandle,
            ReqLLM.StreamChunk,
            ReqLLM.Tool,
            ReqLLM.ToolCall,
            ReqLLM.ToolResult,
            ReqLLM.Generation,
            ReqLLM.Embedding,
            ReqLLM.Response.OutputItem,
            ReqLLM.StreamEvent,
            ReqLLM.ProviderFileReference,
            ReqLLM.PricingContext,
            ReqLLM.Usage.ProviderCost
          ],
          Steps: ~r/ReqLLM\.Step\..*/,
          Streaming: [~r/ReqLLM\.Streaming.*/, ReqLLM.StreamServer],
          Transcription: ~r/ReqLLM\.Transcription.*/,
          Speech: ~r/ReqLLM\.Speech.*/,
          "Provider Extension API": [
            ReqLLM.Provider,
            ReqLLM.Provider.Registry,
            ReqLLM.Provider.Options,
            ReqLLM.Provider.Utils,
            ReqLLM.Providers,
            ReqLLM.Provider.Defaults,
            ReqLLM.Provider.ResponseBuilder,
            ReqLLM.Provider.Defaults.ResponseBuilder,
            ReqLLM.Provider.ChunkAccumulator,
            ReqLLM.Provider.InProcessStream
          ],
          Providers: ~r/ReqLLM\.Providers\..*/,
          "Provider Sessions": [
            ~r/ReqLLM\.OpenAI\..*/,
            ~r/ReqLLM\.Bedrock\..*/,
            ReqLLM.Images.OpenAICompatible
          ],
          Compatibility: ~r/ReqLLM\.Compatibility\..*/,
          "Mix Tasks": ~r/Mix\.Tasks\..*/
        ]
      ]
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

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {ReqLLM.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    checks = if Version.match?(System.version(), "~> 1.20"), do: [:dev, :test], else: []

    [
      {:jason, "~> 1.4"},
      {:dotenvy, "~> 1.2"},
      {:nimble_options, "~> 1.2"},
      {:req, "~> 0.7"},
      {:finch, "~> 0.24"},
      {:mint, ">= 1.12.1 and < 2.0.0"},
      {:goth, "~> 1.4", optional: true},
      {:ex_aws_auth, "~> 1.6", optional: true},
      {:server_sent_events, "~> 1.1.0"},
      {:splode, "~> 0.3.3"},
      {:websockex, "~> 0.5.1"},
      {:zoi, "~> 0.19.0 or ~> 0.20.0"},
      {:jsv, "~> 0.26 and >= 0.26.2"},
      {:llm_db, ">= 2026.12.4"},
      {:kino, "~> 0.14", optional: true},

      # Dev/test dependencies
      {:plumbline, "1.0.0-rc.3", only: checks, runtime: false},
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
      {:git_hooks, "~> 0.9", only: :dev, runtime: false},

      # Optional
      {:igniter, "~> 0.8", optional: true}
    ]
  end

  defp package do
    [
      description: "Composable Elixir library for LLM interactions built on Req & Finch",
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
        ~w(lib priv mix.exs LICENSE README.md COMPATIBILITY.md CHANGELOG.md CONTRIBUTING.md AGENTS.md usage-rules.md guides .formatter.exs)
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", &install_git_hooks/1],
      quality: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "dialyzer"
      ],
      q: ["quality"],
      docs: ["docs --formatter html --formatter markdown"],
      mc: ["req_llm.model_compat"],
      llm: ["req_llm.gen"],
      "test.livebooks": ["test.livebooks"]
    ] ++ release_alias(@version)
  end

  defp install_git_hooks(args) do
    if Application.get_env(:git_hooks, :auto_install, false) do
      Mix.Task.run("git_hooks.install", args)
    end
  end

  # GitOps counts unreleased changes even when a later commit undoes them.
  defp release_alias("1.33.0"), do: ["git_ops.release": &release_1x/1]
  defp release_alias(_), do: []

  defp release_1x(args) do
    Mix.Task.run("loadpaths")
    [{release, _}] = Code.require_file(Path.join(__DIR__, ".agents/lib/release_1x.exs"))
    release.run(args)
  end
end
