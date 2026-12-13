defmodule ReqLLM.Providers.GroqTest do
  @moduledoc """
  Provider-level tests for Groq implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> build_body -> decode_response pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Groq, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Providers.Groq

  defp groq_gpt_oss_model do
    %LLMDB.Model{
      id: "openai/gpt-oss-120b",
      model: "openai/gpt-oss-120b",
      provider: :groq,
      capabilities: %{chat: true, streaming: %{text: true}},
      limits: %{context: 131_072, output: 8192}
    }
  end

  defp reasoning_context do
    %Context{
      messages: [
        %Message{
          role: :user,
          content: [ContentPart.text("How would you build a pyramid?")]
        },
        %Message{
          role: :assistant,
          content: [
            ContentPart.thinking("Plan the answer carefully."),
            ContentPart.text("Use a stable foundation and stack stone courses.")
          ],
          reasoning_details: [
            %ReasoningDetails{
              text: "Plan the answer carefully.",
              provider: :groq,
              format: "groq-reasoning",
              index: 0
            }
          ]
        },
        %Message{
          role: :user,
          content: [ContentPart.text("What is your favorite pyramid?")]
        }
      ]
    }
  end

  test "uses x_groq usage when the finish chunk omits top-level usage" do
    model = groq_gpt_oss_model()
    nested = %{"prompt_tokens" => 25, "completion_tokens" => 2}
    event = %{data: %{"choices" => [], "x_groq" => %{"usage" => nested}, "usage" => nil}}
    {[usage], _} = Groq.decode_stream_event(event, model, Groq.init_stream_state(model))
    assert %{input_tokens: 25, output_tokens: 2} = usage.metadata.usage

    [canonical] =
      Groq.decode_stream_event(put_in(event, [:data, "usage"], %{"prompt_tokens" => 0}), model)

    assert canonical.metadata.usage.input_tokens == 0
  end

  describe "request preparation & pipeline wiring" do
    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")
      prompt = "Hello world"

      {:error, error} = Groq.prepare_request(:unsupported, model, prompt, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      {:ok, wrong_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               Groq.prepare_request(:chat, wrong_model, prompt, [])
    end
  end

  describe "body encoding & context translation" do
    test "build_body preserves atom tool_choice values" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      for tool_choice <- [:auto, :none, :required] do
        body =
          Groq.build_body(:chat, model, context,
            stream: false,
            tools: [tool],
            tool_choice: tool_choice
          )

        assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
        decoded = decoded_request_body(body)

        assert is_list(decoded["tools"])
        assert decoded["tool_choice"] == to_string(tool_choice)
      end
    end

    test "build_body with response_format" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")
      context = context_fixture()

      response_format = %{type: "json_object"}

      body =
        Groq.build_body(:chat, model, context,
          stream: false,
          response_format: response_format
        )

      decoded = decoded_request_body(body)

      assert decoded["response_format"] == %{"type" => "json_object"}
    end

    test "build_body provider-specific options with skip values" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")
      context = context_fixture()

      test_cases = [
        {[service_tier: "auto"], fn json -> refute Map.has_key?(json, "service_tier") end},
        {[reasoning_effort: "default"],
         fn json -> refute Map.has_key?(json, "reasoning_effort") end},
        {[service_tier: "performance"],
         fn json -> assert json["service_tier"] == "performance" end},
        {[reasoning_effort: "high"], fn json -> assert json["reasoning_effort"] == "high" end},
        {[reasoning_format: "json"], fn json -> assert json["reasoning_format"] == "json" end},
        {[search_settings: %{domains: ["example.com"]}],
         fn json ->
           assert json["search_settings"] == %{"domains" => ["example.com"]}
         end}
      ]

      for {provider_opts, assertion} <- test_cases do
        body = Groq.build_body(:chat, model, context, [stream: false] ++ provider_opts)
        decoded = decoded_request_body(body)
        assertion.(decoded)
      end
    end

    test "build_body handles standard OpenAI options" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")
      context = context_fixture()

      test_cases = [
        {[temperature: 0.2, max_tokens: 55, top_p: 0.9, frequency_penalty: 0.1],
         fn json ->
           assert json["temperature"] == 0.2
           assert json["max_tokens"] == 55
           assert json["top_p"] == 0.9
           assert json["frequency_penalty"] == 0.1
         end},
        {[presence_penalty: 0.2, user: "test_user", seed: 12_345],
         fn json ->
           assert json["presence_penalty"] == 0.2
           assert json["user"] == "test_user"
           assert json["seed"] == 12_345
         end},
        {[logit_bias: %{"50256" => -100}],
         fn json -> assert json["logit_bias"] == %{"50256" => -100} end}
      ]

      for {options, assertion} <- test_cases do
        body = Groq.build_body(:chat, model, context, [stream: false] ++ options)
        decoded = decoded_request_body(body)
        assertion.(decoded)
      end
    end

    test "build_body omits unsupported reasoning fields from assistant history" do
      body =
        Groq.build_body(:chat, groq_gpt_oss_model(), reasoning_context(),
          stream: false,
          reasoning_effort: "high"
        )

      decoded = decoded_request_body(body)
      assistant_message = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))

      assert decoded["reasoning_effort"] == "high"
      assert assistant_message["content"] == "Use a stable foundation and stack stone courses."
      refute Map.has_key?(assistant_message, "reasoning_content")
      refute Map.has_key?(assistant_message, "reasoning_details")
    end

    test "prepare_request streaming omits unsupported reasoning fields from assistant history" do
      {:ok, request} =
        Groq.prepare_request(:chat, groq_gpt_oss_model(), reasoning_context(),
          stream: true,
          reasoning_effort: :high
        )

      decoded = decoded_request_body(request)
      assistant_message = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))

      assert decoded["stream"] == true
      assert decoded["reasoning_effort"] == "high"
      assert assistant_message["content"] == "Use a stable foundation and stack stone courses."
      refute Map.has_key?(assistant_message, "reasoning_content")
      refute Map.has_key?(assistant_message, "reasoning_details")
    end
  end

  describe "response decoding & normalization" do
    test "decode_stream_event handles streaming chunks" do
      {:ok, model} = ReqLLM.model("groq:llama-3.1-8b-instant")

      events = [
        %{data: %{"choices" => [%{"delta" => %{"content" => "Hello"}}]}},
        %{data: %{"choices" => [%{"delta" => %{"content" => " world"}}]}},
        %{data: %{"choices" => [%{"finish_reason" => "stop"}]}},
        %{data: "[DONE]"}
      ]

      chunks = Enum.flat_map(events, &Groq.decode_stream_event(&1, model))

      assert [
               %ReqLLM.StreamChunk{type: :content, text: "Hello"},
               %ReqLLM.StreamChunk{type: :content, text: " world"},
               %ReqLLM.StreamChunk{type: :meta, metadata: %{finish_reason: :stop}},
               %ReqLLM.StreamChunk{type: :meta, metadata: %{terminal?: true}}
             ] = chunks
    end
  end

  describe "option translation" do
    test "provider uses default translate_options/3" do
      assert function_exported?(Groq, :translate_options, 3)
    end

    test "provider-specific option handling" do
      schema_keys = Groq.provider_schema().schema |> Keyword.keys()
      supported_opts = Groq.supported_provider_options()

      for provider_option <- schema_keys do
        assert provider_option in supported_opts,
               "Expected #{provider_option} to be in supported options"
      end
    end
  end

  describe "error handling & robustness" do
  end

  test "buffered and streamed think tags preserve Unicode, including an unclosed last block" do
    model = groq_gpt_oss_model()
    parts = ["start<th", "ink>αβγδεζηθι", "κ</thi", "nk>end<think>more"]
    choices = [%{"message" => %{"role" => "assistant", "content" => Enum.join(parts)}}]

    assert {:ok, response} =
             Groq.decode_response(
               http_request(private: %{model: model}),
               http_response(200, %{"choices" => choices})
             )

    assert Enum.map(response.message.content, &{&1.type, &1.text}) == [
             {:text, "start"},
             {:thinking, "αβγδεζηθικ"},
             {:text, "end"},
             {:thinking, "more"}
           ]

    assert List.last(response.context.messages) == response.message

    {chunks, state} =
      Enum.map_reduce(parts, Groq.init_stream_state(model), fn part, state ->
        Groq.decode_stream_event(
          %{data: %{"choices" => [%{"delta" => %{"content" => part}}]}},
          model,
          state
        )
      end)

    {last, empty} = Groq.flush_stream_state(model, state)
    assert {[], ^empty} = Groq.flush_stream_state(model, empty)
    all = List.flatten(chunks) ++ last
    assert Enum.all?(all, &String.valid?(&1.text))
    assert Enum.map_join(Enum.filter(all, &(&1.type == :content)), & &1.text) == "startend"
    assert Enum.map_join(Enum.filter(all, &(&1.type == :thinking)), & &1.text) == "αβγδεζηθικmore"
  end

  test "only models with explicit effort controls receive the translated value" do
    model = groq_gpt_oss_model()

    for effort <- [:low, :medium, :high, "none", :default] do
      assert {opts, []} =
               Groq.translate_options(:chat, model,
                 reasoning_effort: effort,
                 reasoning_token_budget: 31
               )

      assert opts == if(effort == :default, do: [], else: [reasoning_effort: to_string(effort)])
    end

    assert {[], [warning]} =
             Groq.translate_options(:chat, %{model | model: "qwen", id: "qwen"},
               reasoning_effort: :low
             )

    assert warning =~ "<think>"
  end
end
