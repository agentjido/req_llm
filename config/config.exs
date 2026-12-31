import Config

config :llm_db,
  compile_embed: true,
  filter: %{
    allow: %{
      aiapi_network: ["*"],
      alibaba: ["*"],
      alibaba_cn: ["*"],
      amazon_bedrock: ["*"],
      anthropic: ["*"],
      atmorouter: ["*"],
      azure: ["*"],
      bf16: ["*"],
      cerebras: ["*"],
      cohere: ["*"],
      elevenlabs: ["*"],
      fireworks_ai: ["*"],
      github_copilot: ["*"],
      google: ["*"],
      google_vertex: ["*"],
      google_vertex_anthropic: ["*"],
      groq: ["*"],
      haryai: ["*"],
      hopscotch: ["*"],
      inference: ["*"],
      llmapi: ["*"],
      loopling: ["*"],
      meta: ["*"],
      minimax: ["*"],
      moonshotai: ["*"],
      openai: ["*"],
      openrouter: ["*"],
      stepfun: ["*"],
      stepfun_ai: ["*"],
      straitly: ["*"],
      telnyx: ["*"],
      trustedrouter: ["*"],
      typesafe: ["*"],
      uberllm: ["*"],
      venice: ["*"],
      xai: ["*"],
      zai: ["*"],
      zai_coder: ["*"],
      zai_coding_plan: ["*"],
      zenmux: ["*"]
    },
    deny: %{
      anthropic: [
        "claude-3-*",
        "claude-3.*"
      ],
      cerebras: [
        "zai-glm-4.6"
      ],
      google: [
        "gemini-2.0-flash-001",
        "gemini-2.0-flash-exp:free",
        "gemini-2.0-flash-lite-001",
        "gemini-2.5-pro-preview",
        "gemma-*"
      ],
      groq: [
        "meta-llama/llama-4-scout-17b-16e-instruct",
        "meta-llama/llama-guard-4-12b"
      ],
      openai: [
        "codex-mini",
        "chatgpt-4o-latest",
        "computer-use-preview",
        "computer-use-preview-2025-03-11",
        "dall-e-2",
        "dall-e-3",
        "ft-*",
        "gpt-3.5-*",
        "gpt-3.5-turbo",
        "gpt-3.5-turbo-0613",
        "gpt-3.5-turbo-16k",
        "gpt-3.5-turbo-instruct",
        "gpt-4",
        "gpt-4-0314",
        "gpt-4-0613",
        "gpt-4-1106-preview",
        "gpt-4-turbo",
        "gpt-4-turbo-2024-04-09",
        "gpt-4-turbo-preview",
        "gpt-4.1-nano",
        "gpt-4.1-nano-2025-04-14",
        "gpt-4o-2024-05-13",
        "gpt-4o-audio-preview",
        "gpt-4o-audio-preview-2024-12-17",
        "gpt-4o-mini-audio-preview-2024-12-17",
        "gpt-4o-mini-2024-07-18",
        "gpt-4o-mini-realtime-preview-2024-12-17",
        "gpt-4o-mini-search-preview",
        "gpt-4o-mini-search-preview-2025-03-11",
        "gpt-4o-mini-tts-2025-03-20",
        "gpt-4o-search-preview",
        "gpt-4o-search-preview-2025-03-11",
        "gpt-4o:extended",
        "gpt-5-chat",
        "gpt-5-chat-latest",
        "gpt-5-codex",
        "gpt-5.1-chat-latest",
        "gpt-5.1-codex",
        "gpt-5.1-codex-max",
        "gpt-5.1-codex-mini",
        "gpt-5.2-codex",
        "gpt-audio-mini-2025-10-06",
        "gpt-5-image",
        "gpt-5-image-mini",
        "gpt-image-1",
        "gpt-oss-120b",
        "gpt-oss-120b:exacto",
        "gpt-oss-20b",
        "gpt-oss-20b:free",
        "gpt-oss-safeguard-20b",
        "gpt-realtime-mini-2025-10-06",
        "o1",
        "o1-2024-12-17",
        "o1-pro-2025-03-19",
        "o3-deep-research-2025-06-26",
        "o3-mini",
        "o3-mini-2025-01-31",
        "o3-mini-high",
        "o4-mini",
        "o4-mini-2025-04-16",
        "o4-mini-deep-research-2025-06-26",
        "o4-mini-high"
      ],
      openrouter: [
        "auto",
        "deepseek/deepseek-chat-v3.1",
        "deepseek/deepseek-v3.1-terminus",
        "minimax/minimax-01",
        "minimax/minimax-m1",
        "minimax/minimax-m2:free",
        "moonshotai/kimi-k2-thinking",
        "nvidia/nemotron-nano-9b-v2",
        "openai/gpt-5-image",
        "openai/gpt-oss-120b:exacto",
        "openrouter/polaris-alpha",
        "polaris-alpha",
        "qwen/qwen3-coder",
        "qwen/qwen3-next-80b-a3b-instruct",
        "x-ai/grok-3",
        "x-ai/grok-3-beta"
      ]
    }
  }

config :req_llm,
  receive_timeout: 120_000,
  stream_receive_timeout: 120_000,
  stream_pool_timeout: 120_000,
  stream_pool_protocols: [:http1],
  stream_pool_size: 8,
  stream_pool_count: 1,
  stream_pool_strategy: nil,
  metadata_timeout: 120_000,
  thinking_timeout: 300_000

if System.get_env("REQ_LLM_DEBUG") in ~w(1 true yes on) do
  config :logger, level: :debug

  config :req_llm, :debug, true
end

# Git hooks and git_ops for conventional commits (dev only)
if config_env() == :dev do
  # Only install automatically when Git confirms core.hooksPath is unset (exit 1).
  auto_install =
    case System.find_executable("git") do
      nil -> false
      git -> System.cmd(git, ~w(config --get core.hooksPath), stderr_to_stdout: true) == {"", 1}
    end

  config :git_hooks,
    auto_install: auto_install,
    verbose: true,
    hooks: [
      commit_msg: [
        tasks: [
          {:cmd, "mix git_ops.check_message", include_hook_args: true}
        ]
      ],
      pre_push: [
        tasks: [
          {:mix_task, :format, ["--check-formatted"]}
        ]
      ]
    ]

  config :git_ops,
    mix_project: ReqLLM.MixProject,
    changelog_file: "CHANGELOG.md",
    repository_url: "https://github.com/agentjido/req_llm",
    manage_mix_version?: true,
    version_tag_prefix: "v",
    types: [
      feat: [header: "Features"],
      fix: [header: "Bug Fixes"],
      perf: [header: "Performance"],
      refactor: [header: "Refactoring"],
      docs: [hidden?: true],
      test: [hidden?: true],
      chore: [hidden?: true],
      ci: [hidden?: true]
    ]
end

if config_env() in [:dev, :test] do
  import_config "#{config_env()}.exs"
end
