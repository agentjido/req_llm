defmodule ReqLLM.Providers.GroqThinkTagsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Groq, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Groq
  alias ReqLLM.StreamChunk

  defp qwen_model do
    %LLMDB.Model{
      id: "qwen/qwen3-32b",
      model: "qwen/qwen3-32b",
      provider: :groq,
      capabilities: %{chat: true, streaming: true},
      limits: %{context: 131_072, output: 8192}
    }
  end

  defp decode_message(message) do
    context = Context.new([Context.user("What is 2 + 2?")])

    req = %Req.Request{
      options: [context: context, model: "qwen/qwen3-32b", stream: false]
    }

    resp = %Req.Response{
      status: 200,
      body: %{
        "id" => "chatcmpl-think",
        "model" => "qwen/qwen3-32b",
        "choices" => [
          %{"index" => 0, "message" => message, "finish_reason" => "stop"}
        ],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 7, "total_tokens" => 12}
      }
    }

    {_req, decoded} = Groq.decode_response({req, resp})
    decoded.body
  end

  defp parts(%ReqLLM.Response{message: message}) do
    Enum.map(message.content, &{&1.type, &1.text})
  end

  defp content_event(text) do
    %{data: %{"choices" => [%{"index" => 0, "delta" => %{"content" => text}}]}}
  end

  defp stream(deltas) do
    model = qwen_model()

    {chunks, state} =
      Enum.reduce(deltas, {[], Groq.init_stream_state(model)}, fn delta, {acc, state} ->
        {emitted, state} = Groq.decode_stream_event(content_event(delta), model, state)
        {acc ++ emitted, state}
      end)

    {flushed, final_state} = Groq.flush_stream_state(model, state)
    {chunks ++ flushed, final_state}
  end

  defp joined(chunks, type) do
    chunks
    |> Enum.filter(&(&1.type == type))
    |> Enum.map_join(& &1.text)
  end

  describe "decode_response think tag normalization" do
    test "splits a leading think block into thinking and text parts" do
      response =
        decode_message(%{
          "role" => "assistant",
          "content" => "<think>Add the two numbers.</think>The answer is 4."
        })

      assert parts(response) == [thinking: "Add the two numbers.", text: "The answer is 4."]
      assert List.last(response.context.messages) == response.message
      assert ReqLLM.Response.text(response) == "The answer is 4."
    end

    test "keeps text before a think block and treats an unterminated block as thinking" do
      response =
        decode_message(%{"role" => "assistant", "content" => "Sure. <think>still reasoning"})

      assert parts(response) == [text: "Sure. ", thinking: "still reasoning"]
    end

    test "merges adjacent thinking blocks and drops empty segments" do
      response =
        decode_message(%{
          "role" => "assistant",
          "content" => "<think>first </think><think>second</think>"
        })

      assert parts(response) == [thinking: "first second"]
    end

    test "leaves content without think tags untouched" do
      response = decode_message(%{"role" => "assistant", "content" => "Plain answer"})

      assert parts(response) == [text: "Plain answer"]
    end

    test "keeps provider reasoning parts alongside normalized text" do
      response =
        decode_message(%{
          "role" => "assistant",
          "reasoning" => "Native reasoning.",
          "content" => "<think>Tagged.</think>Done."
        })

      assert {:thinking, "Native reasoning."} in parts(response)
      assert {:thinking, "Tagged."} in parts(response)
      assert {:text, "Done."} in parts(response)
    end
  end

  describe "streaming think tag normalization" do
    test "routes think content split across events to thinking chunks" do
      {chunks, final_state} =
        stream(["<thi", "nk>Count the apples carefully</th", "ink>There are three apples."])

      assert joined(chunks, :thinking) == "Count the apples carefully"
      assert joined(chunks, :content) == "There are three apples."
      assert final_state.buffer == ""
      assert Enum.all?(chunks, &match?(%StreamChunk{}, &1))
    end

    test "emits text that precedes a think tag as content" do
      {chunks, _state} = stream(["Intro text <think>why</think>"])

      assert [%StreamChunk{type: :content, text: "Intro text "} | _] = chunks
      assert joined(chunks, :thinking) == "why"
      assert joined(chunks, :content) == "Intro text "
    end

    test "flushes an unterminated thinking buffer as thinking" do
      {chunks, final_state} = stream(["<think>never closed"])

      assert joined(chunks, :thinking) == "never closed"
      assert joined(chunks, :content) == ""
      assert final_state == %{mode: :thinking, buffer: ""}
    end

    test "flush emits nothing for an empty buffer" do
      assert {[], %{mode: :thinking, buffer: ""}} =
               Groq.flush_stream_state(qwen_model(), %{mode: :thinking, buffer: ""})
    end

    test "never splits multibyte characters while holding back a partial tag" do
      text = "Résumé ünïcödé ✓✓✓"
      thinking = "Überlegung ✓✓✓✓"

      {chunks, _state} = stream([text, "<think>" <> thinking, "</think>"])

      assert Enum.all?(chunks, &String.valid?(&1.text))
      assert joined(chunks, :content) == text
      assert joined(chunks, :thinking) == thinking
    end
  end

  describe "translate_options reasoning_effort" do
    test "warns and drops reasoning_effort for models that use think tags" do
      id = "deepseek-r1-distill-llama-70b"
      model = %{qwen_model() | id: id, model: id}

      {opts, warnings} = Groq.translate_options(:chat, model, reasoning_effort: :high)

      refute Keyword.has_key?(opts, :reasoning_effort)

      assert warnings == [
               "reasoning_effort is not supported for #{id} (uses <think> tags instead)"
             ]
    end

    test "maps reasoning_effort atoms to Groq wire values" do
      model = %{qwen_model() | id: "openai/gpt-oss-120b", model: "openai/gpt-oss-120b"}

      for {input, expected} <- [low: "low", medium: "medium", high: "high"] do
        {opts, []} = Groq.translate_options(:chat, model, reasoning_effort: input)
        assert opts[:reasoning_effort] == expected
      end

      {opts, []} = Groq.translate_options(:chat, model, reasoning_effort: :default)
      refute Keyword.has_key?(opts, :reasoning_effort)

      {opts, []} = Groq.translate_options(:chat, model, reasoning_effort: "none")
      assert opts[:reasoning_effort] == "none"
    end
  end

  describe "prepare_request(:object)" do
    test "prepends the structured_output tool to caller tools and forces it" do
      {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

      weather =
        ReqLLM.Tool.new!(
          name: "get_weather",
          description: "Weather lookup",
          parameter_schema: [city: [type: :string, required: true]],
          callback: fn _ -> {:ok, "sunny"} end
        )

      {:ok, request} =
        Groq.prepare_request(:object, "groq:llama-3.1-8b-instant", "Answer",
          compiled_schema: schema,
          tools: [weather]
        )

      assert Enum.map(request.options[:tools], & &1.name) == ["structured_output", "get_weather"]

      assert request.options[:tool_choice] == %{
               type: "function",
               function: %{name: "structured_output"}
             }
    end
  end
end
