defmodule ReqLLM.ModelHelpersTest do
  use ExUnit.Case, async: true

  alias ReqLLM.ModelHelpers

  # Helper to create test model with capabilities
  defp test_model(capabilities) do
    %LLMDB.Model{
      id: "test-model",
      provider: :test,
      capabilities: capabilities
    }
  end

  describe "capability helpers" do
    for {helper, enabled, disabled} <- [
          {:reasoning_enabled?, %{reasoning: %{enabled: true}}, %{reasoning: %{enabled: false}}},
          {:json_native?, %{json: %{native: true}}, %{json: %{native: false}}},
          {:json_schema?, %{json: %{schema: true}}, %{json: %{schema: false}}},
          {:json_strict?, %{json: %{strict: true}}, %{json: %{strict: false}}},
          {:tools_enabled?, %{tools: %{enabled: true}}, %{tools: %{enabled: false}}},
          {:tools_strict?, %{tools: %{strict: true}}, %{tools: %{strict: false}}},
          {:tools_parallel?, %{tools: %{parallel: true}}, %{tools: %{parallel: false}}},
          {:tools_streaming?, %{tools: %{streaming: true}}, %{tools: %{streaming: false}}},
          {:streaming_text?, %{streaming: %{text: true}}, %{streaming: %{text: false}}},
          {:streaming_tool_calls?, %{streaming: %{tool_calls: true}},
           %{streaming: %{tool_calls: false}}},
          {:chat?, %{chat: true}, %{chat: false}}
        ] do
      @enabled enabled
      @disabled disabled

      test "#{helper} distinguishes enabled, disabled, missing and non-model inputs" do
        assert ModelHelpers.unquote(helper)(test_model(@enabled))
        refute ModelHelpers.unquote(helper)(test_model(@disabled))
        refute ModelHelpers.unquote(helper)(test_model(%{}))
        refute ModelHelpers.unquote(helper)(%{})
      end
    end

    test "reasoning and chat helpers reject nil values" do
      refute ModelHelpers.reasoning_enabled?(test_model(%{reasoning: %{enabled: nil}}))
      refute ModelHelpers.reasoning_enabled?(nil)
      refute ModelHelpers.chat?(test_model(%{chat: nil}))
    end
  end

  describe "list_helpers/0" do
    test "returns sorted list of all helper function names" do
      helpers = ModelHelpers.list_helpers()

      assert is_list(helpers)
      assert length(helpers) == 11

      assert :reasoning_enabled? in helpers
      assert :json_native? in helpers
      assert :json_schema? in helpers
      assert :json_strict? in helpers
      assert :tools_enabled? in helpers
      assert :tools_strict? in helpers
      assert :tools_parallel? in helpers
      assert :tools_streaming? in helpers
      assert :streaming_text? in helpers
      assert :streaming_tool_calls? in helpers
      assert :chat? in helpers

      # Verify it's sorted
      assert helpers == Enum.sort(helpers)
    end
  end

  describe "adaptive_thinking_required?/1" do
    test "returns true for string-keyed adaptive-only thinking metadata" do
      model = %LLMDB.Model{
        id: "claude-opus-4-7",
        provider: :anthropic,
        extra: %{
          "capabilities" => %{
            "thinking" => %{
              "types" => %{
                "adaptive" => %{"supported" => true},
                "enabled" => %{"supported" => false}
              }
            }
          }
        }
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns true for atom-keyed adaptive-only thinking metadata" do
      model = %LLMDB.Model{
        id: "claude-opus-4-7",
        provider: :anthropic,
        extra: %{
          capabilities: %{
            thinking: %{
              types: %{
                adaptive: %{supported: true},
                enabled: %{supported: false}
              }
            }
          }
        }
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns true for normalized adaptive-only thinking capabilities" do
      model = %LLMDB.Model{
        id: "claude-opus-4-8",
        provider: :anthropic,
        capabilities: %{
          reasoning: %{
            thinking: %{
              types: ["adaptive"]
            }
          }
        }
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns true for provider adaptive-only thinking metadata" do
      model = %LLMDB.Model{
        id: "claude-opus-4-8",
        provider: :anthropic,
        extra: %{
          provider_capabilities: %{
            thinking: %{
              types: %{
                adaptive: %{supported: true},
                enabled: %{supported: false}
              }
            }
          }
        }
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns false when both supported or neither" do
      model_both = %LLMDB.Model{
        id: "test",
        provider: :anthropic,
        extra: %{
          "capabilities" => %{
            "thinking" => %{
              "types" => %{
                "adaptive" => %{"supported" => true},
                "enabled" => %{"supported" => true}
              }
            }
          }
        }
      }

      refute ModelHelpers.adaptive_thinking_required?(model_both)

      model_none = %LLMDB.Model{id: "test", provider: :anthropic, extra: %{}}
      refute ModelHelpers.adaptive_thinking_required?(model_none)
    end

    test "returns false when adaptive supported but enabled omitted (sparse metadata, not explicit false)" do
      model = %LLMDB.Model{
        id: "test",
        provider: :anthropic,
        extra: %{
          "capabilities" => %{
            "thinking" => %{
              "types" => %{
                "adaptive" => %{"supported" => true}
              }
            }
          }
        }
      }

      refute ModelHelpers.adaptive_thinking_required?(model)
    end

    test "derives sparse Bedrock Claude metadata from the native Anthropic catalog" do
      model = %LLMDB.Model{
        id: "anthropic.claude-opus-4-7-v1:0",
        provider: :amazon_bedrock,
        provider_model_id: "us.anthropic.claude-opus-4-7-v1:0",
        capabilities: %{reasoning: %{enabled: true}},
        extra: %{family: "claude-opus"}
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "derives sparse Vertex Claude metadata from the native Anthropic catalog" do
      model = %LLMDB.Model{
        id: "claude-opus-4-7@20260414",
        provider: :google_vertex_anthropic,
        capabilities: %{reasoning: %{enabled: true}},
        extra: %{family: "claude-opus"}
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "derives sparse Azure Claude metadata from the native Anthropic catalog" do
      model = %LLMDB.Model{
        id: "claude-opus-4-7",
        provider: :azure,
        capabilities: %{reasoning: %{enabled: true}},
        extra: %{family: "claude-opus"}
      }

      assert ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns false for hosted Claude models whose native catalog metadata supports enabled thinking" do
      model = %LLMDB.Model{
        id: "anthropic.claude-opus-4-1-20250805-v1:0",
        provider: :amazon_bedrock,
        provider_model_id: "us.anthropic.claude-opus-4-1-20250805-v1:0",
        capabilities: %{reasoning: %{enabled: true}},
        extra: %{family: "claude-opus"}
      }

      refute ModelHelpers.adaptive_thinking_required?(model)
    end

    test "returns false for non-Model" do
      refute ModelHelpers.adaptive_thinking_required?(%{})
    end
  end

  describe "anthropic_thinking_types/1 and anthropic_thinking_off_type/1" do
    test "reads list and map thinking type metadata" do
      list_model = %LLMDB.Model{
        provider: :anthropic,
        id: "claude-example",
        capabilities: %{reasoning: %{thinking: %{types: ["adaptive", "between_tools"]}}}
      }

      map_model = %LLMDB.Model{
        provider: :anthropic,
        id: "claude-example",
        extra: %{
          capabilities: %{
            thinking: %{
              types: %{adaptive: %{supported: true}, disabled: %{supported: true}, enabled: false}
            }
          }
        }
      }

      assert ModelHelpers.anthropic_thinking_types(list_model) == ["adaptive", "between_tools"]
      assert ModelHelpers.anthropic_thinking_types(map_model) == ["adaptive", "disabled"]
      assert ModelHelpers.anthropic_thinking_off_type(list_model) == "between_tools"
      assert ModelHelpers.anthropic_thinking_off_type(map_model) == "disabled"
    end

    test "falls back to the native Anthropic catalog for sparse hosted Claude models" do
      cases = [
        {:amazon_bedrock, "anthropic.claude-sonnet-5-5", "global.anthropic.claude-sonnet-5-5",
         "between_tools"},
        {:amazon_bedrock, "anthropic.claude-opus-5", "in.anthropic.claude-opus-5", "disabled"},
        {:google_vertex_anthropic, "claude-opus-5-5@default", nil, nil},
        {:azure, "claude-haiku-5-5", nil, "disabled"}
      ]

      for {provider, id, provider_model_id, off_type} <- cases do
        model = %LLMDB.Model{
          id: id,
          provider: provider,
          provider_model_id: provider_model_id,
          capabilities: %{reasoning: %{enabled: true}}
        }

        assert ModelHelpers.anthropic_thinking_types(model) != [], id
        assert ModelHelpers.anthropic_thinking_off_type(model) == off_type, id
      end
    end

    test "returns no types and no off type when metadata is unavailable" do
      model = %LLMDB.Model{
        provider: :anthropic,
        id: "claude-unknown",
        capabilities: %{reasoning: %{enabled: true}}
      }

      assert ModelHelpers.anthropic_thinking_types(model) == []
      assert ModelHelpers.anthropic_thinking_off_type(model) == nil
      assert ModelHelpers.anthropic_thinking_types(%{}) == []
    end

    test "anthropic_thinking_off?/1 recognizes disabled and between_tools in either key style" do
      assert ModelHelpers.anthropic_thinking_off?(%{type: "disabled"})
      assert ModelHelpers.anthropic_thinking_off?(%{"type" => "between_tools"})
      refute ModelHelpers.anthropic_thinking_off?(%{type: "adaptive"})
      refute ModelHelpers.anthropic_thinking_off?(%{"type" => "enabled", "budget_tokens" => 1024})
      refute ModelHelpers.anthropic_thinking_off?(nil)
    end
  end
end
