defmodule ReqLLM.Telemetry.ReasoningContractsTest do
  use ExUnit.Case, async: true

  defp model(provider, id) do
    %LLMDB.Model{provider: provider, id: id, capabilities: %{reasoning: %{enabled: true}}}
  end

  defp reasoning(model, opts, request_source) do
    model
    |> ReqLLM.Telemetry.new_context(
      [context: ReqLLM.Context.new([ReqLLM.Context.user("hi")])] ++ opts,
      operation: :chat
    )
    |> ReqLLM.Telemetry.start_request(request_source)
    |> ReqLLM.Telemetry.reasoning_metadata()
    |> Map.fetch!(:reasoning)
  end

  defp requested(reasoning), do: Map.take(reasoning, [:requested_mode, :requested_effort])

  defp effective(reasoning) do
    Map.take(reasoning, [:effective_mode, :effective_effort, :effective_budget_tokens])
  end

  describe "requested reasoning effort strings" do
    test "parses none, blank, unknown and non-string efforts" do
      openai = model(:openai, "gpt-5")

      assert requested(reasoning(openai, [reasoning_effort: "none"], %{})) ==
               %{requested_mode: :disabled, requested_effort: :none}

      assert requested(reasoning(openai, [reasoning_effort: " high "], %{})) ==
               %{requested_mode: :enabled, requested_effort: :high}

      for effort <- ["   ", "not_a_reasoning_effort_value", 5] do
        assert requested(reasoning(openai, [reasoning_effort: effort], %{})) ==
                 %{requested_mode: :disabled, requested_effort: nil}
      end
    end
  end

  describe "Google thinking" do
    test "maps requested thinking levels given as strings or atoms" do
      google = model(:google, "gemini-3-pro")

      assert requested(reasoning(google, [google_thinking_level: "minimal"], %{})) ==
               %{requested_mode: :enabled, requested_effort: :minimal}

      assert requested(reasoning(google, [google_thinking_level: :minimal], %{})) ==
               %{requested_mode: :enabled, requested_effort: :minimal}
    end

    test "treats a zero thinking budget as disabled" do
      reasoning = reasoning(model(:google, "gemini-2.5-pro"), [google_thinking_budget: 0], %{})

      assert reasoning.requested_mode == :disabled
      assert reasoning.requested_budget_tokens == nil
    end

    test "reads a top-level thinkingConfig level from the request body" do
      body = %{"thinkingConfig" => %{"thinkingLevel" => "high"}}

      assert effective(reasoning(model(:google, "gemini-3-pro"), [], body)) == %{
               effective_mode: :enabled,
               effective_effort: :high,
               effective_budget_tokens: nil
             }
    end
  end

  describe "thinking toggle providers" do
    test "reads the requested toggle from top-level thinking options" do
      zai = model(:zai, "glm-4.6")

      assert reasoning(zai, [thinking: %{type: "enabled"}], %{}).requested_mode == :enabled
      assert reasoning(zai, [thinking: %{type: "disabled"}], %{}).requested_mode == :disabled
    end
  end

  describe "ZenMux reasoning" do
    test "derives the requested mode from the enable flag and depth" do
      zenmux = model(:zenmux, "openai/gpt-5")

      assert requested(reasoning(zenmux, [reasoning: %{enable: false}], %{})) ==
               %{requested_mode: :disabled, requested_effort: nil}

      assert requested(reasoning(zenmux, [reasoning: %{depth: "high"}], %{})) ==
               %{requested_mode: :enabled, requested_effort: :high}
    end

    test "derives the effective mode from the request body" do
      zenmux = model(:zenmux, "openai/gpt-5")

      assert effective(reasoning(zenmux, [], %{"reasoning" => %{"enable" => false}})).effective_mode ==
               :disabled

      assert effective(reasoning(zenmux, [], %{"reasoning" => %{"depth" => "medium"}})) == %{
               effective_mode: :enabled,
               effective_effort: :medium,
               effective_budget_tokens: nil
             }

      assert effective(reasoning(zenmux, [], %{"reasoning_effort" => "low"})) == %{
               effective_mode: :enabled,
               effective_effort: :low,
               effective_budget_tokens: nil
             }
    end
  end

  describe "Alibaba thinking" do
    test "prefers top-level options over provider options" do
      alibaba = model(:alibaba, "qwen3-max")

      reasoning =
        reasoning(
          alibaba,
          [thinking_budget: 2048, provider_options: %{thinking_budget: 0, enable_thinking: true}],
          %{}
        )

      assert reasoning.requested_mode == :enabled
      assert reasoning.requested_budget_tokens == 2048
    end

    test "reads provider options given as a map" do
      reasoning =
        reasoning(
          model(:alibaba, "qwen3-max"),
          [provider_options: %{enable_thinking: false}],
          %{}
        )

      assert reasoning.requested_mode == :disabled
    end

    test "detects a thinking budget in the request body" do
      assert effective(reasoning(model(:alibaba, "qwen3-max"), [], %{"thinking_budget" => 1024})) ==
               %{effective_mode: :enabled, effective_effort: nil, effective_budget_tokens: 1024}
    end
  end

  describe "request bodies that are not maps" do
    test "report reasoning as disabled for every contract" do
      for {provider, id} <- [
            {:anthropic, "claude-sonnet-4-5"},
            {:alibaba, "qwen3-max"},
            {:zai, "glm-4.6"},
            {:zenmux, "openai/gpt-5"}
          ] do
        reasoning = reasoning(model(provider, id), [], "not a json body")

        assert reasoning.effective_mode == :disabled
        refute reasoning.effective?
      end
    end
  end

  describe "contracts from Req requests" do
    test "uses the Bedrock Anthropic formatter to read additional model request fields" do
      body =
        Jason.encode!(%{
          "additionalModelRequestFields" => %{
            "thinking" => %{"type" => "enabled", "budget_tokens" => 2048}
          }
        })

      request =
        Req.new(method: :post, url: "https://bedrock.example/invoke", body: body)
        |> Req.Request.put_private(:formatter, ReqLLM.Providers.AmazonBedrock.Anthropic)

      reasoning = reasoning(model(:amazon_bedrock, "custom-model"), [], request)

      assert reasoning.effective_mode == :enabled
      assert reasoning.effective_budget_tokens == 2048
    end

    test "uses the hosted model family when no formatter is set" do
      thinking_body =
        Jason.encode!(%{"thinking" => %{"type" => "enabled", "budget_tokens" => 1024}})

      for {provider, family} <- [{:azure, "claude"}, {:google_vertex, "claude"}] do
        request =
          Req.new(method: :post, url: "https://hosted.example/v1", body: thinking_body)
          |> Req.Request.register_options([:model_family])
          |> Req.Request.merge_options(model_family: family)

        reasoning = reasoning(model(provider, "custom-deployment"), [], request)

        assert reasoning.effective_mode == :enabled
        assert reasoning.effective_budget_tokens == 1024
      end

      gemini_request =
        Req.new(
          method: :post,
          url: "https://vertex.example/v1",
          body:
            Jason.encode!(%{
              "generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 512}}
            })
        )
        |> Req.Request.register_options([:model_family])
        |> Req.Request.merge_options(model_family: "gemini")

      reasoning = reasoning(model(:google_vertex, "custom-deployment"), [], gemini_request)
      assert reasoning.effective_budget_tokens == 512

      gpt_request =
        Req.new(
          method: :post,
          url: "https://azure.example/v1",
          body: Jason.encode!(%{"reasoning_effort" => "low"})
        )
        |> Req.Request.register_options([:model_family])
        |> Req.Request.merge_options(model_family: "gpt")

      reasoning = reasoning(model(:azure, "custom-deployment"), [], gpt_request)
      assert reasoning.effective_effort == :low
    end
  end
end
