defmodule Provider.OpenAI.ResponsesAPI.RequestOptionsTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.OpenAI.ResponsesAPIHelpers, only: [build_request: 1]

  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @moduletag :capture_log

  describe "deep research models" do
    test "inject web_search when no tools are given" do
      assert deep_research_body(nil)["tools"] == [%{"type" => "web_search"}]
    end

    test "prepend web_search ahead of tools that cannot do research" do
      lookup =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look up a record",
          parameter_schema: [id: [type: :string]],
          callback: fn _ -> {:ok, "ok"} end
        )

      assert [%{"type" => "web_search"}, %{"type" => "function", "name" => "lookup"}] =
               deep_research_body([lookup])["tools"]
    end

    test "keep the caller's research tools unchanged" do
      for {tool, type} <- [
            {%{"type" => "web_search_preview"}, "web_search_preview"},
            {%{type: "file_search"}, "file_search"}
          ] do
        assert [%{"type" => ^type}] = deep_research_body([tool])["tools"]
      end
    end

    test "other models get no tools injected" do
      body = build_request(tools: nil) |> ResponsesAPI.encode_body() |> json_body()
      refute Map.has_key?(body, "tools")
    end
  end

  describe "reasoning options" do
    test "a summary without an effort sends only the summary" do
      body = encode(reasoning_summary: :detailed)
      assert body["reasoning"] == %{"summary" => "detailed"}
    end

    test "values that are neither atoms nor strings are dropped" do
      assert encode(reasoning_effort: 3)["reasoning"] == nil
      refute Map.has_key?(encode(reasoning_effort: 3, reasoning_summary: 1), "reasoning")

      assert encode(reasoning_effort: :low, reasoning_summary: 1)["reasoning"] == %{
               "effort" => "low"
             }
    end
  end

  describe "text format and verbosity" do
    test "verbosity alone is sent without a format" do
      assert encode(provider_options: [verbosity: :low])["text"] == %{"verbosity" => "low"}
    end

    test "a non-schema response format sends nothing unless verbosity is set" do
      refute Map.has_key?(encode(provider_options: [response_format: %{type: "text"}]), "text")

      assert encode(provider_options: [response_format: %{type: "text"}, verbosity: "high"])[
               "text"
             ] == %{"verbosity" => "high"}
    end

    test "a json_schema format carries the verbosity alongside it" do
      format = %{
        type: "json_schema",
        json_schema: %{name: "person", strict: true, schema: [name: [type: :string]]}
      }

      text = encode(provider_options: [response_format: format, verbosity: :medium])["text"]

      assert text["verbosity"] == "medium"
      assert text["format"]["name"] == "person"
      assert text["format"]["schema"]["properties"]["name"] == %{"type" => "string"}
    end
  end

  describe "tool choice" do
    test "string choices map to the wire values and unknown choices are omitted" do
      for choice <- ["auto", "none", "required"] do
        assert encode(tool_choice: choice)["tool_choice"] == choice
      end

      refute Map.has_key?(encode(tool_choice: "sometimes"), "tool_choice")
    end
  end

  describe "input encoding" do
    test "explicit tool outputs are serialized to strings" do
      body =
        encode(
          provider_options: [
            tool_outputs: [
              %{call_id: "call_text", output: "done"},
              %{call_id: "call_map", output: %{"total" => 5}},
              %{call_id: "call_int", output: 42}
            ]
          ]
        )

      outputs = Enum.filter(body["input"], &(&1["type"] == "function_call_output"))

      assert Enum.map(outputs, &{&1["call_id"], &1["output"]}) == [
               {"call_text", "done"},
               {"call_map", ~s({"total":5})},
               {"call_int", "42"}
             ]
    end

    test "drops tool messages without a call id and user messages without content" do
      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{role: :user, content: []},
          %ReqLLM.Message{
            role: :tool,
            tool_call_id: nil,
            content: [ReqLLM.Message.ContentPart.text("orphan")]
          },
          ReqLLM.Context.user("Hello")
        ]
      }

      assert encode(context: context)["input"] == [
               %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "Hello"}]}
             ]
    end

    test "replays only this provider's reasoning, without encrypted content when unsigned" do
      details = [
        %ReasoningDetails{
          index: 1,
          provider: :anthropic,
          text: "foreign",
          signature: "sig",
          provider_data: %{}
        },
        %ReasoningDetails{
          index: 0,
          provider: :openai,
          text: "Use the tool",
          signature: nil,
          provider_data: %{"id" => "rs_1"}
        }
      ]

      context = %ReqLLM.Context{
        messages: [
          ReqLLM.Context.user("Hi"),
          %ReqLLM.Message{
            role: :assistant,
            content: [ReqLLM.Message.ContentPart.text("Hello")],
            reasoning_details: details
          },
          %ReqLLM.Message{
            role: :assistant,
            content: [ReqLLM.Message.ContentPart.text("Again")],
            reasoning_details: []
          },
          ReqLLM.Context.user("Continue")
        ]
      }

      reasoning = Enum.filter(encode(context: context)["input"], &(&1["type"] == "reasoning"))

      assert reasoning == [
               %{
                 "type" => "reasoning",
                 "id" => "rs_1",
                 "summary" => [%{"type" => "summary_text", "text" => "Use the tool"}]
               }
             ]
    end
  end

  describe "attach_stream/4" do
    test "returns a request error when the body cannot be encoded" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               ResponsesAPI.attach_stream(
                 model,
                 ReqLLM.context("Hi"),
                 [
                   api_key: "test-key",
                   provider_options: [tool_outputs: [%{call_id: "c", output: %{pid: self()}}]]
                 ],
                 nil
               )

      assert reason =~ "Failed to build Responses API streaming request"
    end
  end

  defp deep_research_body(tools) do
    model = %LLMDB.Model{
      provider: :openai,
      id: "o4-research-test",
      extra: %{category: "deep_research"}
    }

    request = build_request(id: model.id, tools: tools)
    request = %{request | options: Map.put(request.options, :req_llm_model, model)}
    request |> ResponsesAPI.encode_body() |> json_body()
  end

  defp encode(opts) do
    opts |> build_request() |> ResponsesAPI.encode_body() |> json_body()
  end

  defp json_body(request), do: ReqLLM.Test.Helpers.json_body(request)
end
