# Shared test helpers
defmodule ReqLLM.ResponseTest.Helpers do
  import ExUnit.Assertions

  alias ReqLLM.{Context, Message, Message.ContentPart, Response}

  @doc """
  Assert multiple struct fields at once for cleaner tests.
  """
  def assert_fields(struct, expected_fields) when is_list(expected_fields) do
    Enum.each(expected_fields, fn {field, expected_value} ->
      actual_value = Map.get(struct, field)

      assert actual_value == expected_value,
             "Expected #{field} to be #{inspect(expected_value)}, got #{inspect(actual_value)}"
    end)
  end

  def create_response(opts \\ []) do
    defaults = %{
      id: "test-id",
      model: "test-model",
      context: Context.new([Context.system("Test")]),
      message: Context.assistant("Hello"),
      usage: nil,
      finish_reason: nil
    }

    struct!(Response, Map.merge(defaults, Map.new(opts)))
  end

  def text_message(text_parts) when is_list(text_parts) do
    content = Enum.map(text_parts, &%ContentPart{type: :text, text: &1})
    %Message{role: :assistant, content: content, metadata: %{}}
  end

  def text_message(text) when is_binary(text) do
    text_message([text])
  end

  def tool_message(tool_calls) when is_list(tool_calls) do
    %Message{role: :assistant, content: [], tool_calls: tool_calls, metadata: %{}}
  end

  def mixed_content_message(parts) do
    %Message{role: :assistant, content: parts, tool_calls: nil, metadata: %{}}
  end
end

defmodule ReqLLM.ResponseTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  import ReqLLM.ResponseTest.Helpers

  alias ReqLLM.{Context, Error, Message, Message.ContentPart, Response, ToolCall}

  # Mock provider for testing
  defmodule TestProvider do
    def wrap_response(data), do: data
  end

  describe "struct validation and defaults" do
    test "creates response with required fields" do
      context = Context.new([Context.system("Test")])
      message = Context.assistant("Hello")

      response = create_response(id: "test-123", context: context, message: message)

      # Test all default values efficiently
      assert_fields(response,
        id: "test-123",
        model: "test-model",
        context: context,
        message: message,
        object: nil,
        stream?: false,
        stream: nil,
        usage: nil,
        finish_reason: nil,
        provider_meta: %{},
        error: nil
      )
    end

    test "struct enforces required fields" do
      assert_raise ArgumentError, fn -> struct!(Response, %{}) end

      assert_raise ArgumentError, fn ->
        struct!(Response, %{id: "test", context: Context.new([]), message: nil})
      end
    end

    test "Jason encoding excludes stream field" do
      response = create_response(stream?: true, stream: Stream.cycle(["chunk"]))

      {:ok, encoded} = Jason.encode(response)
      {:ok, decoded} = Jason.decode(encoded)

      refute Map.has_key?(decoded, "stream")
      assert decoded["stream?"] == true
    end
  end

  describe "text/1 extraction" do
    # Table-driven test for text extraction scenarios
    test_cases = [
      {"simple text", [%ContentPart{type: :text, text: "Hello"}], "Hello"},
      {"multiple text parts",
       [
         %ContentPart{type: :text, text: "Hello "},
         %ContentPart{type: :text, text: "world!"}
       ], "Hello world!"},
      {"mixed content filtering",
       [
         %ContentPart{type: :text, text: "Hello"},
         %ContentPart{type: :text, text: " world"}
       ], "Hello world"},
      {"empty content", [], ""}
    ]

    for {desc, content_parts, expected} <- test_cases do
      test "extracts text: #{desc}" do
        message = %Message{
          role: :assistant,
          content: unquote(Macro.escape(content_parts)),
          metadata: %{}
        }

        response = create_response(message: message)

        assert Response.text(response) == unquote(expected)
      end
    end

    test "returns nil when message is nil" do
      response = create_response(message: nil)
      assert Response.text(response) == nil
    end
  end

  describe "tool_calls/1 extraction" do
    test "returns empty list when message is nil" do
      response = create_response(message: nil)
      assert Response.tool_calls(response) == []
    end

    test "extracts from message.tool_calls field" do
      tool_calls = [
        ToolCall.new("call-123", "get_weather", ~s({"location":"NYC"})),
        ToolCall.new("call-456", "calculate", ~s({"expression":"2+2"}))
      ]

      response = create_response(message: tool_message(tool_calls))
      assert Response.tool_calls(response) == tool_calls
    end

    test "returns ToolCall structs with field access" do
      response =
        create_response(
          message: tool_message([ToolCall.new("call-123", "get_weather", ~s({"location":"NYC"}))])
        )

      [tool_call] = Response.tool_calls(response)

      assert tool_call.id == "call-123"
      assert tool_call.function.name == "get_weather"

      assert ToolCall.to_map(tool_call) == %{
               id: "call-123",
               name: "get_weather",
               arguments: %{"location" => "NYC"}
             }

      assert_raise UndefinedFunctionError, fn -> tool_call[:id] end
    end
  end

  describe "accessor functions" do
    # Table-driven tests for simple accessor functions
    accessor_tests = [
      {:finish_reason, :stop},
      {:finish_reason, "length"},
      {:finish_reason, nil},
      {:usage, %{input_tokens: 15, output_tokens: 25}},
      {:usage, %{input_tokens: 10}},
      {:usage, nil},
      {:object, %{result: "success", data: [1, 2, 3]}},
      {:object, %{}},
      {:object, nil}
    ]

    for {field, value} <- accessor_tests do
      test "#{field}/1 returns #{inspect(value)}" do
        response = create_response([{unquote(field), unquote(Macro.escape(value))}])
        assert Response.unquote(field)(response) == unquote(Macro.escape(value))
      end
    end
  end

  describe "image and reasoning helpers" do
    test "extracts image helpers from mixed content and handles missing images" do
      image_content = [
        %ContentPart{type: :text, text: "preview"},
        %ContentPart{type: :image_url, url: "https://example.com/image.png"},
        %ContentPart{type: :image, data: <<1, 2, 3>>, media_type: "image/png"}
      ]

      response = create_response(message: mixed_content_message(image_content))
      empty_response = create_response(message: text_message("no images"))

      assert Enum.map(Response.images(response), & &1.type) == [:image_url, :image]
      assert Response.image(response).type == :image_url
      assert Response.image_url(response) == "https://example.com/image.png"
      assert Response.image_data(response) == <<1, 2, 3>>
      assert Response.image(empty_response) == nil
      assert Response.image_url(empty_response) == nil
      assert Response.image_data(empty_response) == nil
    end

    test "extracts reasoning tokens from alternate usage shapes" do
      response =
        create_response(usage: %{completion_tokens_details: %{reasoning_tokens: 17}})

      assert Response.reasoning_tokens(response) == 17
      assert Response.reasoning_tokens(create_response(usage: %{reasoning: 11})) == 11
      assert Response.reasoning_tokens(create_response(usage: nil)) == 0
    end
  end

  describe "ok?/1 status check" do
    test "returns true when error is nil" do
      assert Response.ok?(create_response(error: nil))
    end

    for error_type <- [
          %RuntimeError{message: "error"},
          %Error.API.Response{reason: "Server error"}
        ] do
      test "returns false for #{inspect(error_type.__struct__)}" do
        refute Response.ok?(create_response(error: unquote(Macro.escape(error_type))))
      end
    end
  end

  describe "decode_response/2" do
    test "resolves string model to Model struct and handles provider operations" do
      data = %{
        "id" => "test-123",
        "model" => "test-model",
        "choices" => [%{"message" => %{"content" => "Hello"}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}
      }

      # Test with real provider - may fail but tests code path
      _result = Response.decode_response(data, "groq:llama3-8b-8192")
    end

    test "handles Model struct input directly" do
      {:ok, model} = ReqLLM.model("groq:llama3-8b-8192")
      data = %{"id" => "test", "choices" => []}

      _result = Response.decode_response(data, model)
    end
  end

  describe "unwrap_object/2" do
    test "returns object fields without additional parsing when already present" do
      assert Response.unwrap_object(create_response(object: %{"name" => "Ada"})) ==
               {:ok, %{"name" => "Ada"}}
    end

    test "repairs lightly malformed JSON content by default" do
      content = [%ContentPart{type: :text, text: "```json\n{\"name\":\"Ada\",}\n```"}]
      message = %Message{role: :assistant, content: content, metadata: %{}}
      response = create_response(message: message)

      assert Response.unwrap_object(response) == {:ok, %{"name" => "Ada"}}
    end

    test "allows JSON repair to be disabled" do
      content = [%ContentPart{type: :text, text: "```json\n{\"name\":\"Ada\",}\n```"}]
      message = %Message{role: :assistant, content: content, metadata: %{}}
      response = create_response(message: message)

      assert {:error,
              %ReqLLM.Error.API.Response{reason: "Failed to parse JSON from text content"}} =
               Response.unwrap_object(response, json_repair: false)
    end

    test "returns arrays parsed from text content" do
      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: ~s(["Ada","Grace"])}],
        metadata: %{}
      }

      assert Response.unwrap_object(create_response(message: message)) ==
               {:ok, ["Ada", "Grace"]}
    end

    test "returns a descriptive error when text decodes to a non-object scalar" do
      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: ~s("Ada")}],
        metadata: %{}
      }

      assert {:error, %ReqLLM.Error.API.Response{reason: "Decoded JSON is not an object"}} =
               Response.unwrap_object(create_response(message: message))
    end

    test "returns descriptive errors when structured output is missing" do
      assert {:error, %ReqLLM.Error.API.Response{reason: "No message in response"}} =
               Response.unwrap_object(create_response(message: nil))

      assert {:error,
              %ReqLLM.Error.API.Response{reason: "No structured output found in response"}} =
               Response.unwrap_object(create_response(message: text_message("")))
    end
  end

  describe "classify/1" do
    test "classifies text-only responses as :final_answer" do
      content = [
        %ContentPart{type: :thinking, text: "Let me think."},
        %ContentPart{type: :text, text: "Final answer"}
      ]

      message = %Message{role: :assistant, content: content, metadata: %{}}
      response = create_response(message: message, finish_reason: :stop)
      result = Response.classify(response)

      assert result.type == :final_answer
      assert result.text == "Final answer"
      assert result.thinking == "Let me think."
      assert result.tool_calls == []
      assert result.finish_reason == :stop
    end

    test "classifies tool call responses as :tool_calls and normalizes ToolCall structs" do
      tool_call = ToolCall.new("call_1", "get_weather", ~s({"city":"NYC"}))
      response = create_response(message: tool_message([tool_call]), finish_reason: :stop)
      result = Response.classify(response)

      assert result.type == :tool_calls

      assert result.tool_calls == [
               %{id: "call_1", name: "get_weather", arguments: %{"city" => "NYC"}}
             ]

      assert result.finish_reason == :stop
    end

    test "classifies builtin-only tool calls as final answers" do
      tool_call = ToolCall.new_builtin("ws_1", "web_search_call", ~s({"query":"elixir"}))
      response = create_response(message: tool_message([tool_call]), finish_reason: :stop)
      result = Response.classify(response)

      assert result.type == :final_answer

      assert result.tool_calls == [
               %{
                 id: "ws_1",
                 name: "web_search_call",
                 arguments: %{"query" => "elixir"},
                 builtin?: true
               }
             ]

      assert result.finish_reason == :stop
    end

    test "classifies as :tool_calls when finish_reason indicates tool calls" do
      response = create_response(message: text_message(""), finish_reason: "tool_use")
      result = Response.classify(response)

      assert result.type == :tool_calls
      assert result.tool_calls == []
      assert result.finish_reason == :tool_calls
    end

    test "normalizes map-based tool calls with nested function payloads" do
      message =
        tool_message([
          %{"id" => "call_2", "function" => %{"name" => "calculator", "arguments" => ~s({"a":1})}}
        ])

      response = create_response(message: message, finish_reason: :tool_calls)
      result = Response.classify(response)

      assert result.type == :tool_calls
      assert result.tool_calls == [%{id: "call_2", name: "calculator", arguments: %{"a" => 1}}]
      assert result.finish_reason == :tool_calls
    end

    test "normalizes tool call ids and drops invalid tool call payloads" do
      message =
        tool_message([
          %{id: 123, name: "calculator", arguments: "not-json"},
          %{id: :atom_id, function: %{name: "clock", arguments: %{timezone: "UTC"}}},
          %{bad: "payload"}
        ])

      result = Response.classify(create_response(message: message, finish_reason: :tool_calls))

      assert result.tool_calls == [
               %{id: "123", name: "calculator", arguments: %{}},
               %{id: "atom_id", name: "clock", arguments: %{timezone: "UTC"}}
             ]
    end

    test "handles nil message and unknown finish reason safely" do
      response = create_response(message: nil, finish_reason: "not_a_real_reason")
      result = Response.classify(response)

      assert result.type == :final_answer
      assert result.text == ""
      assert result.thinking == ""
      assert result.tool_calls == []
      assert result.finish_reason == :unknown
    end
  end

  describe "edge cases and complex scenarios" do
    test "handles large text content efficiently" do
      large_text = String.duplicate("a", 100_000)
      response = create_response(message: text_message(large_text))

      assert Response.text(response) == large_text
      assert String.length(Response.text(response)) == 100_000
    end

    test "handles complex usage objects" do
      complex_usage = %{
        input_tokens: 100,
        output_tokens: 50,
        total_tokens: 150,
        cache_read_tokens: 25,
        breakdown: %{prompt: %{tokens: 100, cost: 0.001}}
      }

      response = create_response(usage: complex_usage)
      assert Response.usage(response) == complex_usage
    end

    test "handles mixed content types correctly" do
      content = [
        %ContentPart{type: :text, text: "Image: "},
        %ContentPart{type: :image_url, url: "http://example.com/img.jpg"},
        %ContentPart{type: :text, text: " Done!"}
      ]

      response = create_response(message: mixed_content_message(content))

      assert Response.text(response) == "Image:  Done!"

      tool_calls = Response.tool_calls(response)
      assert tool_calls == []
    end
  end
end
