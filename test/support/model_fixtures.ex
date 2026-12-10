defmodule ReqLLM.Test.ModelFixtures do
  @moduledoc false

  def openai_4o(id) do
    schema? = id != "gpt-4o"

    %LLMDB.Model{
      provider: :openai,
      id: id,
      extra: %{wire: %{protocol: "openai_responses"}},
      limits: %{output: 16_384, context: 128_000},
      capabilities: %{chat: true, json: %{schema: schema?}, tools: %{enabled: true, strict: true}},
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 0.15},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 0.6},
          %{id: "token.cache_read", kind: "token", per: 1_000_000, rate: 0.075}
        ]
      }
    }
  end

  def openai_gpt5(id) do
    {output, input_rate, output_rate, cache_rate} =
      case id do
        "gpt-5-mini" -> {16_384, 0.25, 2.0, 0.025}
        id when id in ["gpt-5-nano", "gpt-5-nano-2025-08-07"] -> {8192, 0.05, 0.4, 0.005}
      end

    %LLMDB.Model{
      provider: :openai,
      id: id,
      extra: %{wire: %{protocol: "openai_responses"}},
      capabilities: %{chat: true, reasoning: %{enabled: true}, tools: %{enabled: true}},
      limits: %{output: output},
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: input_rate},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: output_rate},
          %{id: "token.cache_read", kind: "token", per: 1_000_000, rate: cache_rate},
          %{id: "tool.web_search", kind: "tool", tool: "web_search", per: 1000, rate: 10.0},
          %{
            id: "tool.web_search_preview",
            kind: "tool",
            tool: "web_search_preview",
            per: 1000,
            rate: 10.0
          }
        ]
      }
    }
  end

  def anthropic_sonnet_45 do
    %LLMDB.Model{
      provider: :anthropic,
      id: "claude-sonnet-4-5-20250929",
      model: "claude-sonnet-4-5-20250929",
      limits: %{output: 8192, context: 200_000},
      capabilities: %{
        chat: true,
        json: %{schema: true},
        tools: %{enabled: true},
        streaming: %{text: true, tool_calls: true}
      },
      cost: %{input: 3.0, output: 15.0, cache_read: 0.3, cache_write: 3.75},
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 3.0},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 15.0},
          %{id: "tool.web_search", kind: "tool", tool: "web_search", per: 1000, rate: 10.0}
        ]
      }
    }
  end

  def vertex_openai(id, family) do
    %LLMDB.Model{
      provider: :google_vertex,
      id: id,
      extra: %{family: family},
      capabilities: %{chat: true, reasoning: %{enabled: true}}
    }
  end
end
