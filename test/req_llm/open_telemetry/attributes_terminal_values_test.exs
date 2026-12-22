defmodule ReqLLM.OpenTelemetry.AttributesTerminalValuesTest do
  use ExUnit.Case, async: true

  alias ReqLLM.OpenTelemetry.Attributes

  @model %LLMDB.Model{provider: :anthropic, id: "claude-sonnet-4-5"}

  describe "request reasoning attributes" do
    test "stringifies the requested effort and keeps the budget" do
      for {effort, expected} <- [{:high, "high"}, {"medium", "medium"}] do
        attributes =
          Attributes.start(%{
            model: @model,
            reasoning: %{requested_effort: effort, requested_budget_tokens: 2048}
          })

        assert attributes["gen_ai.request.reasoning.effort"] == expected
        assert attributes["gen_ai.request.reasoning.budget_tokens"] == 2048
      end
    end

    test "omits efforts that are missing or not a name" do
      for effort <- [nil, 3] do
        attributes = Attributes.start(%{model: @model, reasoning: %{requested_effort: effort}})

        refute Map.has_key?(attributes, "gen_ai.request.reasoning.effort")
        refute Map.has_key?(attributes, "gen_ai.request.reasoning.budget_tokens")
      end
    end
  end

  describe "finish reasons" do
    defp finish_reasons(reason) do
      Map.get(Attributes.terminal(%{finish_reason: reason}), "gen_ai.response.finish_reasons")
    end

    test "normalizes single reasons of any type" do
      assert finish_reasons(:stop) == ["stop"]
      assert finish_reasons("length") == ["length"]
      assert finish_reasons({:error, :overloaded}) == ["{:error, :overloaded}"]
    end

    test "drops unknown reasons" do
      assert finish_reasons(:unknown) == nil
      assert finish_reasons("unknown") == nil
      assert finish_reasons([:unknown, nil]) == nil
      assert finish_reasons([:stop, :unknown, "tool_calls"]) == ["stop", "tool_calls"]
    end
  end

  describe "response attributes" do
    test "reads response_id and falls back to the requested model id of a plain map model" do
      attributes =
        Attributes.terminal(%{
          model: %{"id" => "custom-model"},
          response_payload: %{"response_id" => "resp_9", "model" => ""}
        })

      assert attributes["gen_ai.response.id"] == "resp_9"
      assert attributes["gen_ai.response.model"] == "custom-model"
    end

    test "ignores response payloads that are not maps" do
      attributes = Attributes.terminal(%{model: @model, response_payload: "opaque"})

      refute Map.has_key?(attributes, "gen_ai.response.id")
      refute Map.has_key?(attributes, "gen_ai.response.model")
    end
  end

  describe "OpenAI extensions" do
    test "prefer the api_type hint from string-keyed provider_meta" do
      metadata = %{
        provider: :openai,
        model: %LLMDB.Model{provider: :openai, id: "gpt-5"},
        server: %{path: "/v1/chat/completions"},
        response_payload: %{
          "provider_meta" => %{
            "api_type" => "responses",
            "service_tier" => "flex",
            "system_fingerprint" => "fp_1"
          }
        }
      }

      assert Attributes.start(metadata)["openai.api.type"] == "responses"

      terminal = Attributes.terminal(metadata)
      assert terminal["openai.response.service_tier"] == "flex"
      assert terminal["openai.response.system_fingerprint"] == "fp_1"
    end

    test "leave the api type unset for unrecognized endpoint paths" do
      attributes =
        Attributes.start(%{
          provider: :azure,
          model: %LLMDB.Model{provider: :azure, id: "gpt-5"},
          server: %{path: "/v1/audio/speech"}
        })

      refute Map.has_key?(attributes, "openai.api.type")
    end

    test "are not emitted when the provider is not an atom" do
      metadata = %{provider: "openai", server: %{path: "/v1/responses"}}

      refute Map.has_key?(Attributes.start(metadata), "openai.api.type")
    end
  end

  describe "input tokens" do
    test "adds cache reads to input when the provider reports them apart and no writes happened" do
      assert Attributes.input_tokens(%{
               input_tokens: 10,
               cache_read_input_tokens: 4,
               input_includes_cached: false
             }) == 14
    end
  end

  describe "cost_breakdown/1" do
    test "returns the numeric cost fields" do
      metadata = %{usage: %{input_cost: 0.1, output_cost: 0.2, total_cost: 0.3}}

      assert Attributes.cost_breakdown(metadata) == %{
               "input" => 0.1,
               "output" => 0.2,
               "total" => 0.3
             }
    end

    test "returns nil without usage or for non-map metadata" do
      assert Attributes.cost_breakdown(%{usage: nil}) == nil
      assert Attributes.cost_breakdown(%{usage: %{input_cost: "free"}}) == nil
      assert Attributes.cost_breakdown(nil) == nil
    end
  end

  describe "exception attributes" do
    test "derive error.type from atoms and tagged tuples" do
      assert Attributes.exception(%{error: :timeout})["error.type"] == "timeout"
      assert Attributes.exception(%{error: {:closed, :econnreset}})["error.type"] == "closed"
    end

    test "render exception messages from strings, atoms and other terms" do
      assert Attributes.exception_event(%{error: "boom"}) == %{
               "exception.type" => "_OTHER",
               "exception.message" => "boom"
             }

      assert Attributes.exception_event(%{error: :timeout})["exception.message"] == "timeout"

      assert Attributes.exception_event(%{error: {:closed, :econnreset}})["exception.message"] ==
               "{:closed, :econnreset}"

      assert Attributes.exception_event(%{http_status: 503}) == %{"exception.type" => "503"}
    end
  end
end
