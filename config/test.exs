import Config

video_ids = ~w(MiniMax-H3 MiniMax-H3-Highspeed MiniMax-H3-Lite)

router_chat = %{
  capabilities: %{
    chat: true,
    tools: %{enabled: true},
    streaming: %{tool_calls: true},
    reasoning: %{enabled: true}
  }
}

config :llm_db,
  compile_embed: false,
  integrity_policy: :warn,
  custom: %{
    # Keep test and recording IDs available without replacing catalog fields.
    azure: [models: %{"gpt-image-1" => %{}}],
    elevenlabs: [models: %{"scribe_v2" => %{}}],
    minimax: [models: Map.new(video_ids, &{&1, %{}})],
    trustedrouter: [
      models: %{
        "trustedrouter/confidential" => %{capabilities: %{chat: true}},
        "deepseek/deepseek-v4-flash" => router_chat,
        "google/gemini-3.5-flash-lite" => router_chat,
        "openai/text-embedding-3-small" => %{capabilities: %{embeddings: true}},
        "voyage/rerank-2.5" => %{capabilities: %{rerank: true}},
        "tongyi-mai/z-image-turbo" => %{modalities: %{input: [:text], output: [:image]}},
        "x-ai/grok-voice-tts-1.0" => %{modalities: %{input: [:text], output: [:audio]}},
        "openai/whisper-1" => %{modalities: %{input: [:audio], output: [:text]}},
        "bytedance/seedance-2.5" => %{modalities: %{input: [:text], output: [:video]}},
        "trustedrouter/trev-1.0" => %{
          capabilities: %{chat: false, evaluate: true},
          execution: %{
            evaluate: %{
              supported: true,
              family: "openrouter_decisions",
              wire_protocol: "openrouter_decisions",
              path: "/v1/evaluate",
              provider_model_id: "trustedrouter/trev-1.0"
            }
          }
        }
      }
    ],
    atmorouter: [
      name: "AtmoRouter",
      base_url: "https://atmorouter.dev/v1",
      env: ["ATMOROUTER_API_KEY"],
      models: %{
        "zai/glm-5.4" => %{capabilities: %{chat: true, tools: %{enabled: true}}}
      }
    ],
    straitly: [
      name: "Straitly",
      base_url: "https://api.straitly.ai/v1",
      env: ["STRAITLY_API_KEY"],
      models: %{
        "claude-sonnet-5-5" => %{
          capabilities: %{
            chat: true,
            streaming: %{text: true, tool_calls: true},
            tools: %{enabled: true}
          }
        },
        "deepseek/deepseek-v4-1-flash" => %{
          capabilities: %{
            chat: true,
            streaming: %{text: true, tool_calls: true},
            tools: %{enabled: true}
          }
        }
      }
    ],
    # The labels recording uses this retired offer's original output limit.
    google_vertex: [models: %{"gemini-2.5-flash" => %{limits: %{output: 65_536}}}],
    anthropic: [
      name: "Anthropic",
      base_url: "https://api.anthropic.com",
      env: ["ANTHROPIC_API_KEY"],
      doc: "https://docs.anthropic.com",
      models: %{
        "claude-sonnet-4-5-20250929" => %{
          name: "Claude Sonnet 4.5",
          family: "claude-4.5",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 200_000, output: 8192},
          cost: %{input: 3.0, output: 15.0}
        },
        "claude-3-5-haiku-20241022" => %{
          name: "Claude 3.5 Haiku",
          family: "claude-3.5",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 200_000, output: 8192},
          cost: %{input: 0.8, output: 4.0}
        },
        "claude-3-sonnet-20240229" => %{
          name: "Claude 3 Sonnet",
          family: "claude-3",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 200_000, output: 4096}
        },
        "claude-3-haiku-20240307" => %{
          name: "Claude 3 Haiku",
          family: "claude-3",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 200_000, output: 4096},
          aliases: ["claude-3-haiku"]
        }
      }
    ],
    openai: [
      name: "OpenAI",
      base_url: "https://api.openai.com/v1",
      env: ["OPENAI_API_KEY"],
      doc: "https://platform.openai.com/docs",
      models: %{
        "gpt-4o-mini" => %{
          name: "GPT-4o mini",
          family: "gpt-4o",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 128_000, output: 16_384},
          cost: %{input: 0.15, output: 0.60}
        },
        "gpt-3.5-turbo" => %{
          name: "GPT-3.5 Turbo",
          family: "gpt-3.5",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 16_385, output: 4096},
          cost: %{input: 0.50, output: 1.50}
        },
        "gpt-4" => %{
          name: "GPT-4",
          family: "gpt-4",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 8192, output: 8192}
        },
        "gpt-4o" => %{
          name: "GPT-4o",
          family: "gpt-4o",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 128_000, output: 16_384}
        },
        "o1-mini" => %{
          name: "o1-mini",
          family: "o1",
          capabilities: %{chat: true, reasoning: %{enabled: true}},
          limits: %{context: 128_000, output: 65_536},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        "o3-mini" => %{
          name: "o3-mini",
          family: "o3",
          capabilities: %{chat: true, reasoning: %{enabled: true}},
          limits: %{context: 200_000, output: 100_000},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        "o4-mini" => %{
          name: "o4-mini",
          family: "o4",
          capabilities: %{
            chat: true,
            reasoning: %{enabled: true},
            tools: %{enabled: true, streaming: true}
          },
          limits: %{context: 200_000, output: 100_000},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        "gpt-5" => %{
          name: "GPT-5",
          family: "gpt-5",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 200_000, output: 32_768},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        # Replay web search and client tool billing with the rates from LLMDB 2026.12.3.
        "gpt-5-mini" => %{
          name: "GPT-5 mini",
          family: "gpt-5",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 128_000, output: 16_384},
          cost: %{input: 0.25, output: 2.0, cache_read: 0.025},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        "gpt-5-nano" => %{
          name: "GPT-5 nano",
          family: "gpt-5",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 64_000, output: 8192},
          cost: %{input: 0.05, output: 0.4, cache_read: 0.005},
          extra: %{wire: %{protocol: "openai_responses"}}
        },
        "text-embedding-3-small" => %{
          name: "Text Embedding 3 Small",
          family: "embedding",
          capabilities: %{embeddings: true}
        },
        "text-embedding-3-large" => %{
          name: "Text Embedding 3 Large",
          family: "embedding",
          capabilities: %{embeddings: true}
        }
      }
    ],
    google: [
      name: "Google",
      base_url: "https://generativelanguage.googleapis.com",
      env: ["GOOGLE_API_KEY"],
      models: %{
        "gemini-2.0-flash" => %{
          name: "Gemini 2.0 Flash",
          family: "gemini-2",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 1_000_000, output: 8192}
        },
        "gemini-2.0-flash-exp" => %{
          name: "Gemini 2.0 Flash Exp",
          family: "gemini-2",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 1_000_000, output: 8192}
        },
        "gemini-1.5-pro" => %{
          name: "Gemini 1.5 Pro",
          family: "gemini-1.5",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 2_000_000, output: 8192}
        },
        "gemini-1.5-flash" => %{
          name: "Gemini 1.5 Flash",
          family: "gemini-1.5",
          capabilities: %{chat: true, tools: %{enabled: true, streaming: true}},
          limits: %{context: 1_000_000, output: 8192}
        },
        "text-embedding-004" => %{
          name: "Text Embedding 004",
          family: "embedding",
          capabilities: %{embeddings: true}
        },
        "gemini-embedding-001" => %{
          name: "Gemini Embedding 001",
          family: "embedding",
          capabilities: %{embeddings: true}
        }
      }
    ],
    groq: [
      name: "Groq",
      base_url: "https://api.groq.com/openai/v1",
      env: ["GROQ_API_KEY"],
      models: %{
        "llama3-8b-8192" => %{
          name: "Llama 3 8B",
          family: "llama3",
          capabilities: %{chat: true},
          limits: %{context: 8192, output: 8192}
        },
        "llama-3.1-8b-instant" => %{
          name: "Llama 3.1 8B Instant",
          family: "llama3",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 8192, output: 8192}
        }
      }
    ],
    xai: [
      name: "xAI",
      base_url: "https://api.x.ai/v1",
      env: ["XAI_API_KEY"],
      models: %{
        "grok-2" => %{
          name: "Grok 2",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        },
        "grok-2-1212" => %{
          name: "Grok 2 1212",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        },
        "grok-3" => %{
          name: "Grok 3",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        },
        "grok-3-mini" => %{
          name: "Grok 3 mini",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        },
        "grok-4" => %{
          name: "Grok 4",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        },
        "grok-beta" => %{
          name: "Grok Beta",
          family: "grok",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 131_072, output: 8192}
        }
      }
    ],
    openrouter: [
      name: "OpenRouter",
      base_url: "https://openrouter.ai/api/v1",
      env: ["OPENROUTER_API_KEY"],
      models: %{
        "google/gemini-2.5-flash" => %{},
        "openai/gpt-4" => %{
          name: "OpenAI GPT-4",
          family: "gpt-4",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 8192, output: 8192}
        },
        "anthropic/claude-3-haiku" => %{
          name: "Claude 3 Haiku",
          family: "claude-3",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 200_000, output: 4096},
          aliases: []
        },
        "google/gemini-3-flash-preview" => %{
          name: "Gemini 3 Flash Preview",
          family: "gemini-3",
          capabilities: %{
            chat: true,
            tools: %{enabled: true, streaming: true},
            reasoning: %{enabled: true}
          },
          limits: %{context: 1_048_576, output: 65_535},
          cost: %{input: 0.5, output: 3.0}
        }
      }
    ],
    amazon_bedrock: [
      name: "Amazon Bedrock",
      base_url: "https://bedrock-runtime.us-east-1.amazonaws.com",
      env: ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"],
      models: %{
        "anthropic.claude-3-haiku-20240307-v1:0" => %{
          name: "Claude 3 Haiku",
          family: "claude-3",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 200_000, output: 4096}
        },
        "cohere.command-text-v14" => %{
          name: "Cohere Command Text v14",
          family: "command",
          capabilities: %{chat: true},
          limits: %{context: 4096, output: 4096}
        },
        "cohere.embed-english-v3" => %{
          name: "Cohere Embed English v3",
          family: "embed",
          capabilities: %{embeddings: true}
        }
      }
    ],
    hopscotch: [
      name: "Hopscotch",
      base_url: "https://api.hopscotchlabs.ai/v1",
      env: ["HOPSCOTCH_API_KEY"],
      models: %{
        "z-ai/glm-5.3" => %{
          name: "GLM-5.3",
          family: "glm",
          capabilities: %{
            chat: true,
            reasoning: %{enabled: true},
            # The recordings cover text streams. The local HTTP test covers streamed objects.
            streaming: %{text: true, tool_calls: false},
            tools: %{enabled: true, forced_choice: false}
          },
          limits: %{context: 1_000_000, output: 128_000}
        },
        "cohere/embed-english-v3.0" => %{
          name: "Cohere Embed English v3.0",
          family: "embed",
          capabilities: %{chat: false, embeddings: true}
        }
      }
    ],
    telnyx: [
      name: "Telnyx",
      base_url: "https://api.telnyx.com/v2/ai/openai",
      env: ["TELNYX_API_KEY"],
      models: %{
        "zai-org/GLM-5.3-Flash" => %{
          name: "GLM-5.3-Flash",
          family: "glm",
          capabilities: %{
            chat: true,
            reasoning: %{enabled: true},
            streaming: %{text: true, tool_calls: true},
            tools: %{enabled: true}
          },
          limits: %{context: 1_048_576}
        },
        "thenlper/gte-large" => %{
          name: "GTE Large",
          family: "embed",
          capabilities: %{chat: false, embeddings: true}
        }
      }
    ],
    loopling: [
      name: "loopling",
      base_url: "https://loopling.ai/v1",
      env: ["LOOPLING_API_KEY"],
      models: %{
        "happywan" => %{
          name: "HappyWan",
          modalities: %{input: [:text, :image, :video, :audio], output: [:video]}
        }
      }
    ],
    zenmux: [
      name: "Zenmux",
      base_url: "https://zenmux.ai/api/v1",
      env: ["ZENMUX_API_KEY"],
      models: %{
        "openai/gpt-4" => %{
          name: "GPT-4 (Zenmux)",
          family: "gpt-4",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 8192, output: 8192}
        },
        "openai/o1" => %{
          name: "o1 (Zenmux)",
          family: "o1",
          capabilities: %{chat: true, reasoning: %{enabled: true}},
          limits: %{context: 128_000, output: 65_536}
        },
        "xiaomi/mimo-v2-flash" => %{
          name: "Mimo V2 Flash",
          family: "mimo",
          capabilities: %{chat: true, tools: %{enabled: true}},
          limits: %{context: 32_768, output: 4096}
        }
      }
    ]
  }

config :logger, :console,
  level: :warning,
  format: "$time $metadata[$level] $message\n",
  metadata: [:req_llm, :component]

# The text suite runs all applicable scenarios unless an entry lists a smaller sample.
text_sample = %{
  "trustedrouter:trustedrouter/confidential" => [:basic],
  "trustedrouter:deepseek/deepseek-v4-flash" => :all,
  "trustedrouter:google/gemini-3.5-flash-lite" => :all,
  "anthropic:claude-haiku-4-5-20251001" => :all,
  "google:gemini-3.5-flash-lite" => :all,
  "openai:gpt-6-luna" => :all,
  "openai:chat-latest" => [:basic, :streaming],
  "amazon_bedrock:cohere.command-r-plus-v1:0" => [:basic, :streaming],
  "azure:claude-haiku-4-5" => [:streaming, :object_streaming],
  "llmapi:gpt-4o-mini" => [:basic, :streaming]
}

config :req_llm, :sample_text_models, Map.keys(text_sample)
config :req_llm, :sample_text_scenarios, text_sample

config :req_llm,
       :sample_evaluate_models,
       ~w(trustedrouter:trustedrouter/trev-1.0 openrouter:typesafe/jev-1.13 openai:gpt-6-luna google:gemini-decision-1 typesafe:jev-1.13.0)

config :req_llm, :sample_embedding_models, ~w(
    trustedrouter:openai/text-embedding-3-small
    openai:text-embedding-3-small
    google:gemini-embedding-2
    azure:text-embedding-3-small
    amazon_bedrock:cohere.embed-english-v3
  )
config :req_llm, :sample_image_models, ~w(
    trustedrouter:tongyi-mai/z-image-turbo
    openai:gpt-image-2.5-sunburst
    google:gemini-2.5-flash-image
    azure:gpt-image-2
    xai:grok-imagine-image
  )

config :req_llm, :sample_video_models, [
  "minimax:MiniMax-H3",
  "loopling:happywan",
  "trustedrouter:bytedance/seedance-2.5"
]

config :req_llm,
       :sample_speech_models,
       ~w(trustedrouter:x-ai/grok-voice-tts-1.0 openai:tts-1 elevenlabs:eleven_flash_v2_5)

config :req_llm, :sample_transcription_models, ~w(
    trustedrouter:openai/whisper-1
    openai:whisper-1
    elevenlabs:scribe_v2
    groq:whisper-large-v3-turbo
    openrouter:openai/gpt-4o-mini-transcribe
    openrouter:elevenlabs/scribe-v2
  )
config :req_llm, :sample_rerank_models, ["cohere:rerank-v3.5", "trustedrouter:voyage/rerank-2.5"]
config :req_llm, :sample_ocr_models, []
config :req_llm, :test_sample_per_provider, 1

config :req_llm,
  receive_timeout: 300_000,
  stream_receive_timeout: 300_000,
  stream_pool_timeout: 300_000,
  stream_pool_protocols: [:http1],
  stream_pool_size: 8,
  stream_pool_count: 1,
  stream_pool_strategy: nil
