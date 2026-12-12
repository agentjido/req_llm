defmodule ReqLLM.Providers.ZenmuxTest do
  @moduledoc """
  Provider-level tests for Zenmux implementation.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Zenmux, async: true

  alias ReqLLM.Providers.Zenmux

  describe "request preparation & pipeline wiring" do
    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      context = context_fixture()

      {:error, error} = Zenmux.prepare_request(:embedding, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "operation: :embedding not supported"
    end
  end

  describe "body encoding & option translation" do
    test "translate_options maps max_tokens to max_completion_tokens" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      opts = [max_tokens: 100]

      {translated_opts, _warnings} = Zenmux.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 100
      refute Keyword.has_key?(translated_opts, :max_tokens)
    end

    test "translate_options handles reasoning_effort" do
      {:ok, model} = ReqLLM.model("zenmux:openai/o1")

      cases = [
        {:none, "none"},
        {:minimal, "minimal"},
        {:low, "low"},
        {:medium, "medium"},
        {:high, "high"},
        {:xhigh, "xhigh"},
        {:default, nil},
        {nil, nil}
      ]

      for {input, expected} <- cases do
        opts = [reasoning_effort: input]
        {translated_opts, _} = Zenmux.translate_options(:chat, model, opts)

        assert translated_opts[:reasoning_effort] == expected
      end
    end

    test "build_body includes Zenmux-specific fields" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      context = context_fixture()

      zenmux_opts = [
        provider: %{routing: %{type: "priority"}},
        model_routing_config: %{preference: "fastest"},
        reasoning: %{depth: "full"},
        web_search_options: %{enabled: true},
        verbosity: "high",
        max_completion_tokens: 500,
        reasoning_effort: "high"
      ]

      body = Zenmux.build_body(:chat, model, context, zenmux_opts)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["provider"] == %{"routing" => %{"type" => "priority"}}
      assert decoded["model_routing_config"] == %{"preference" => "fastest"}
      assert decoded["reasoning"] == %{"depth" => "full"}
      assert decoded["web_search_options"] == %{"enabled" => true}
      assert decoded["verbosity"] == "high"
      assert decoded["max_completion_tokens"] == 500
      assert decoded["reasoning_effort"] == "high"
    end

    test "build_body adds stream_options when streaming" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      context = context_fixture()

      body = Zenmux.build_body(:chat, model, context, stream: true)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["stream_options"] == %{"include_usage" => true}
    end

    test "build_body translates tool_choice format" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      context = context_fixture()

      body =
        Zenmux.build_body(:chat, model, context,
          operation: :chat,
          tool_choice: %{type: "tool", name: "my_tool"}
        )

      decoded = decoded_request_body(body)

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "my_tool"}
             }
    end

    test "build_body preserves atom tool_choice values" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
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
          Zenmux.build_body(:chat, model, context,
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
  end

  describe "object generation" do
    test "prepare_request for :object transforms into chat with tool" do
      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [compiled_schema: schema]
      {:ok, request} = Zenmux.prepare_request(:object, model, context, opts)

      assert request.private[:options][:tool_choice] == %{
               type: "function",
               function: %{name: "structured_output"}
             }

      assert length(request.private[:options][:tools]) == 1

      tool = hd(request.private[:options][:tools])
      assert tool.name == "structured_output"
      assert tool.parameter_schema == schema.schema
    end

    test "prepare_request for :object sets default max_tokens" do
      {:ok, model} =
        ReqLLM.model(%{provider: :zenmux, id: "xiaomi/mimo-v2-flash", limits: %{output: 8192}})

      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      {:ok, req1} = Zenmux.prepare_request(:object, model, context, compiled_schema: schema)
      assert req1.private[:options][:max_completion_tokens] == model.limits.output

      {:ok, req2} =
        Zenmux.prepare_request(:object, model, context, compiled_schema: schema, max_tokens: 50)

      assert req2.private[:options][:max_completion_tokens] == 200

      {:ok, req3} =
        Zenmux.prepare_request(:object, model, context, compiled_schema: schema, max_tokens: 1000)

      assert req3.private[:options][:max_completion_tokens] == 1000
    end
  end

  describe "response decoding" do
    test "decode_response handles DeepSeek tool calls in reasoning" do
      reasoning_text =
        ~s(Thinking... <｜tool▁call▁begin｜>weather<｜tool▁sep｜>{"location":"Paris"}<｜tool▁call▁end｜>)

      response_body = %{
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => "",
              "reasoning" => reasoning_text
            },
            "finish_reason" => "tool_calls"
          }
        ]
      }

      mock_resp = http_response(200, response_body)

      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")

      mock_req =
        http_request(
          private: %{
            model: model,
            req_llm_model: model,
            context: context_fixture(),
            stream: false
          }
        )

      assert {:ok, %ReqLLM.Response{} = response} = Zenmux.decode_response(mock_req, mock_resp)
      message = response.message

      assert is_list(message.tool_calls)
      assert length(message.tool_calls) == 1

      tool_call = hd(message.tool_calls)
      assert ReqLLM.ToolCall.name(tool_call) == "weather"
      assert ReqLLM.ToolCall.args_map(tool_call) == %{"location" => "Paris"}

      assert ReqLLM.Response.text(response) == "Thinking..."
    end

    test "decode_response extracts reasoning_details" do
      details = [%{"type" => "reasoning.text", "text" => "logic"}]

      response_body = %{
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => "result",
              "reasoning_details" => details
            }
          }
        ]
      }

      mock_resp = http_response(200, response_body)

      {:ok, model} = ReqLLM.model("zenmux:xiaomi/mimo-v2-flash")

      mock_req =
        http_request(
          private: %{
            model: model,
            req_llm_model: model,
            context: context_fixture(),
            stream: false
          }
        )

      assert {:ok, %ReqLLM.Response{} = response} = Zenmux.decode_response(mock_req, mock_resp)

      assert response.message.reasoning_details == details
    end
  end
end
