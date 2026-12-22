defmodule ReqLLM.Providers.AmazonBedrock.ConverseToolsTest do
  @moduledoc """
  Tests Converse request encoding of tool definitions, tool choice, replayed
  tool calls and tool results.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.AmazonBedrock.{Anthropic, Converse, Meta, OpenAI}

  setup do
    tool =
      ReqLLM.Tool.new!(
        name: "get_weather",
        description: "Get the weather",
        parameter_schema: [city: [type: :string, required: true]],
        callback: fn _ -> {:ok, "sunny"} end
      )

    %{tool: tool, context: Context.new([Context.user("Weather in Paris?")])}
  end

  describe "tools" do
    test "uses tools persisted on the context when no tools option is given", %{
      tool: tool,
      context: context
    } do
      request =
        Converse.format_request("amazon.nova-pro-v1:0", Map.put(context, :tools, [tool]), [])

      assert [%{"toolSpec" => %{"name" => "get_weather"}}] = request["toolConfig"]["tools"]
    end

    test "omits toolConfig for an empty tools list", %{context: context} do
      request = Converse.format_request("amazon.nova-pro-v1:0", context, tools: [])

      refute Map.has_key?(request, "toolConfig")
    end
  end

  describe "tool choice" do
    test "maps every supported tool choice form", %{tool: tool, context: context} do
      for {choice, expected} <- [
            {"auto", %{"auto" => %{}}},
            {:required, %{"any" => %{}}},
            {%{"type" => "tool", "name" => "get_weather"},
             %{"tool" => %{"name" => "get_weather"}}},
            {%{type: "any"}, %{"any" => %{}}},
            {%{"type" => "any"}, %{"any" => %{}}},
            {%{type: "auto"}, %{"auto" => %{}}},
            {%{"type" => "auto"}, %{"auto" => %{}}}
          ] do
        request =
          Converse.format_request("anthropic.claude-3-haiku-20240307-v1:0", context,
            tools: [tool],
            tool_choice: choice,
            formatter_module: Anthropic
          )

        assert request["toolConfig"]["toolChoice"] == expected
      end
    end

    test "is left out for model families without Converse tool choice", %{
      tool: tool,
      context: context
    } do
      for {model_id, formatter} <- [
            {"openai.gpt-oss-120b-1:0", OpenAI},
            {"meta.llama3-70b-instruct-v1:0", Meta}
          ] do
        request =
          Converse.format_request(model_id, context,
            tools: [tool],
            tool_choice: :required,
            formatter_module: formatter
          )

        assert [_] = request["toolConfig"]["tools"]
        refute Map.has_key?(request["toolConfig"], "toolChoice")
      end
    end
  end

  describe "replayed tool calls" do
    test "encodes map tool calls with JSON, map and nil arguments" do
      calls = [
        %{"id" => "call_a", "name" => "a", "arguments" => ~s({"x":1})},
        %{id: "call_b", name: "b", arguments: %{"y" => 2}},
        %{id: "call_c", name: "c", arguments: nil}
      ]

      results = Enum.map(~w(call_a call_b call_c), &Context.tool_result(&1, "done"))

      context =
        Context.new(
          [Context.user("Go"), %Message{role: :assistant, content: [], tool_calls: calls}] ++
            results
        )

      [_user, assistant, _results] =
        Converse.format_request("amazon.nova-pro-v1:0", context, [])["messages"]

      assert assistant["content"] == [
               %{"toolUse" => %{"toolUseId" => "call_a", "name" => "a", "input" => %{"x" => 1}}},
               %{"toolUse" => %{"toolUseId" => "call_b", "name" => "b", "input" => %{"y" => 2}}},
               %{"toolUse" => %{"toolUseId" => "call_c", "name" => "c", "input" => %{}}}
             ]
    end
  end

  describe "tool results" do
    test "encodes structured output when the result has no content" do
      for {output, expected} <- [
            {%{"temp" => 21}, ~s({"temp":21})},
            {["a", "b"], ~s(["a","b"])},
            {"plain", "plain"},
            {21, "21"},
            {nil, ""}
          ] do
        message = %Message{
          role: :tool,
          tool_call_id: "call_1",
          content: [],
          metadata: %{tool_output: output}
        }

        assert [%{"role" => "user", "content" => [block]}] =
                 Converse.format_request("amazon.nova-pro-v1:0", Context.new([message]), [])[
                   "messages"
                 ]

        assert block == %{
                 "toolResult" => %{"toolUseId" => "call_1", "content" => [%{"text" => expected}]}
               }
      end
    end

    test "marks a string-keyed error result as failed for Amazon models" do
      message = %Message{
        role: :tool,
        tool_call_id: "call_1",
        content: [ContentPart.text("City not found")],
        metadata: %{"is_error" => true}
      }

      assert [%{"content" => [%{"toolResult" => result}]}] =
               Converse.format_request("amazon.nova-pro-v1:0", Context.new([message]), [])[
                 "messages"
               ]

      assert result["status"] == "error"
      assert result["content"] == [%{"text" => "City not found"}]
    end
  end

  describe "documents" do
    test "names a document without a filename or title Document" do
      part = %ContentPart{type: :file, data: "%PDF-1.4", media_type: "application/pdf"}
      context = Context.new([Context.user([ContentPart.text("Summarize"), part])])

      [%{"content" => [_text, %{"document" => document}]}] =
        Converse.format_request("amazon.nova-pro-v1:0", context, [])["messages"]

      assert document["name"] == "Document"
      assert document["format"] == "pdf"
    end
  end

  describe "guard_content" do
    test "rejects parts that cannot be guarded" do
      for {part, message} <- [
            {ContentPart.text("hi", %{guard_content: %{qualifiers: "query"}}),
             "guard_content qualifiers must be a list"},
            {%ContentPart{
               type: :file,
               data: "%PDF",
               media_type: "application/pdf",
               metadata: %{guard_content: %{}}
             }, "guard_content needs a non-empty text or image part"}
          ] do
        error =
          assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
            Converse.format_request(
              "amazon.nova-pro-v1:0",
              Context.new([Context.user([part])]),
              []
            )
          end

        assert Exception.message(error) =~ message
      end
    end

    test "guards text with an options map that has no qualifiers" do
      part = ContentPart.text("Check this", %{guard_content: %{}})

      [%{"content" => [block]}] =
        Converse.format_request("amazon.nova-pro-v1:0", Context.new([Context.user([part])]), [])[
          "messages"
        ]

      assert block == %{"guardContent" => %{"text" => %{"text" => "Check this"}}}
    end
  end
end
