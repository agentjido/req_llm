defmodule ReqLLM.Providers.MoonshotAIOptionsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.MoonshotAI

  defp kimi_k3_model do
    %LLMDB.Model{
      id: "kimi-k3",
      model: "kimi-k3",
      provider_model_id: "kimi-k3",
      provider: :moonshotai,
      capabilities: %{chat: true, reasoning: %{enabled: true}},
      limits: %{context: 1_048_576, output: 1_048_576},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp k2_model do
    %{kimi_k3_model() | id: "kimi-k2.6", model: "kimi-k2.6", provider_model_id: "kimi-k2.6"}
  end

  describe "Kimi K3 reasoning_effort" do
    test ":default and the string \"max\" become :max without warnings" do
      for effort <- [:default, "max"] do
        {translated, warnings} =
          MoonshotAI.translate_options(:chat, kimi_k3_model(), reasoning_effort: effort)

        assert translated[:reasoning_effort] == :max
        assert warnings == []
      end
    end

    test "non-canonical efforts are replaced with :max and reported" do
      {translated, warnings} =
        MoonshotAI.translate_options(:chat, kimi_k3_model(), reasoning_effort: "turbo")

      assert translated[:reasoning_effort] == :max

      assert warnings == [
               ~s(Kimi K3 only supports reasoning_effort :max; replaced "turbo" with :max.)
             ]
    end
  end

  describe "Kimi K3 provider_options" do
    test "removes thinking from map provider_options and keeps the other entries" do
      {translated, warnings} =
        MoonshotAI.translate_options(:chat, kimi_k3_model(),
          provider_options: %{"thinking" => %{"type" => "enabled"}, prompt_cache_key: "session-1"}
        )

      assert translated[:provider_options] == %{prompt_cache_key: "session-1"}

      assert warnings == [
               "Kimi K3 always reasons; removed the K2.x thinking option from the request."
             ]
    end

    test "keeps keyword provider_options that do not carry thinking" do
      {translated, []} =
        MoonshotAI.translate_options(:chat, kimi_k3_model(),
          provider_options: [prompt_cache_key: "s"]
        )

      assert translated[:provider_options] == [prompt_cache_key: "s"]
    end
  end

  describe "K2.x thinking encoding" do
    test "omits thinking values that are not maps" do
      request = %Req.Request{
        options: [
          context: ReqLLM.Context.new([ReqLLM.Context.user("hi")]),
          model: "kimi-k2.6",
          stream: false,
          provider_options: [thinking: :enabled]
        ],
        private: %{req_llm_model: k2_model()}
      }

      body = request |> MoonshotAI.encode_body() |> ReqLLM.Test.Helpers.json_body()

      refute Map.has_key?(body, "thinking")
    end

    test "leaves options of other models untouched" do
      opts = [
        reasoning_effort: :low,
        max_tokens: 10,
        provider_options: [thinking: %{type: "enabled"}]
      ]

      assert MoonshotAI.translate_options(:chat, k2_model(), opts) == {opts, []}
    end
  end
end
