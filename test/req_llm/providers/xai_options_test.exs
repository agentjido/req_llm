defmodule ReqLLM.Providers.XAIOptionsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.XAI, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.XAI

  defp model(id), do: ReqLLM.model!("xai:#{id}")

  describe "translate_options reasoning_effort" do
    test "maps atoms to wire strings on models that accept reasoning_effort" do
      for {input, wire} <- [low: "low", medium: "medium", high: "high", default: "default"] do
        {opts, []} = XAI.translate_options(:chat, model("grok-3-mini"), reasoning_effort: input)
        assert opts[:reasoning_effort] == wire
      end
    end

    test "accepts reasoning_effort on grok-4-1-fast models" do
      {opts, []} =
        XAI.translate_options(:chat, model("grok-4-1-fast-reasoning"), reasoning_effort: :low)

      assert opts[:reasoning_effort] == "low"
    end

    test "drops reasoning_effort with a warning on models without the control" do
      for id <- ["grok-build-0.1", "grok-3"] do
        model = %LLMDB.Model{id: id, model: id, provider: :xai}
        {opts, warnings} = XAI.translate_options(:chat, model, reasoning_effort: :high)

        refute Keyword.has_key?(opts, :reasoning_effort)
        assert warnings == ["reasoning_effort is not supported by #{id} and will be ignored"]
      end
    end

    test "removes reasoning_token_budget" do
      {opts, _warnings} =
        XAI.translate_options(:chat, model("grok-3"), reasoning_token_budget: 1024)

      refute Keyword.has_key?(opts, :reasoning_token_budget)
    end
  end

  describe "translate_options tool splitting" do
    test "moves a single built-in tool given as :tools into xai_tools" do
      {opts, []} = XAI.translate_options(:chat, model("grok-4.3"), tools: %{type: :x_search})

      assert opts[:xai_tools] == [%{"type" => "x_search"}]
      refute Keyword.has_key?(opts, :tools)
    end

    test "treats nil tools as no tools" do
      {opts, []} = XAI.translate_options(:chat, model("grok-4.3"), tools: nil)

      refute Keyword.has_key?(opts, :tools)
      refute Keyword.has_key?(opts, :xai_tools)
    end

    test "keeps function tools, drops live_search and leaves untyped maps in tools" do
      function_tool =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Lookup",
          parameter_schema: [q: [type: :string]],
          callback: fn _ -> {:ok, "ok"} end
        )

      untyped = %{type: 42, name: "custom"}

      {opts, []} =
        XAI.translate_options(:chat, model("grok-4.3"),
          tools: [function_tool, %{type: "live_search"}, %{type: "web_search"}, untyped]
        )

      assert opts[:tools] == [function_tool, untyped]
      assert opts[:xai_tools] == [%{"type" => "web_search"}]
    end

    test "does not duplicate web_search when search_parameters is also given" do
      {opts, warnings} =
        XAI.translate_options(:chat, model("grok-4.3"),
          xai_tools: [%{type: "web_search", allowed_domains: ["x.ai"]}],
          search_parameters: %{mode: "on"}
        )

      assert opts[:xai_tools] == [%{"type" => "web_search", "allowed_domains" => ["x.ai"]}]

      assert warnings == [
               "search_parameters is deprecated. Use xai_tools with %{type: \"web_search\"} instead."
             ]
    end
  end

  describe "prepare_request(:object) schema handling" do
    test "rejects JSON schemas that use allOf in json_schema mode" do
      schema = %{
        "type" => "object",
        "allOf" => [%{"properties" => %{"a" => %{"type" => "string"}}}]
      }

      assert {:error, %ReqLLM.Error.Invalid.Schema{reason: reason}} =
               XAI.prepare_request(:object, "xai:grok-4.3", "Return data",
                 compiled_schema: %{schema: schema, name: "data"}
               )

      assert reason =~ "xAI does not support allOf"
    end

    test "closes raw object schemas and drops unsupported constraints" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "tags" => %{
            "type" => "array",
            "items" => %{"type" => "string", "maxLength" => 5},
            "minItems" => 1
          }
        },
        "required" => ["tags"]
      }

      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-4.3", "Return tags",
          compiled_schema: %{schema: schema, name: "tags"}
        )

      sent = request.options[:response_format].json_schema.schema

      assert sent["additionalProperties"] == false
      assert sent["properties"]["tags"] == %{"type" => "array", "items" => %{"type" => "string"}}
    end
  end

  describe "Responses API request encoding" do
    test "maps max_completion_tokens to max_output_tokens and drops empty tools" do
      context = Context.new([Context.user("hi")])

      request = %Req.Request{
        options: [
          context: context,
          model: "grok-4.3",
          stream: false,
          xai_api_type: :responses,
          xai_tools: [],
          max_completion_tokens: 321
        ],
        private: %{req_llm_model: model("grok-4.3")}
      }

      body = request |> XAI.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["max_output_tokens"] == 321
      refute Map.has_key?(body, "max_completion_tokens")
      refute Map.has_key?(body, "tools")
    end

    test "omits xai_tools with no usable type without dropping valid tools" do
      tools = [
        %{},
        %{type: nil},
        %{type: ""},
        %{type: 42},
        %{"type" => "live_search"},
        %{type: :web_search},
        %{"type" => "x_search"}
      ]

      {opts, []} = XAI.translate_options(:chat, model("grok-4.3"), xai_tools: tools)
      expected = [%{"type" => "web_search"}, %{"type" => "x_search"}]
      assert opts[:xai_tools] == expected

      for api <- [:responses, :chat] do
        request = %Req.Request{
          options: [
            context: Context.new([Context.user("hi")]),
            model: "grok-4.3",
            stream: false,
            xai_api_type: api,
            xai_tools: tools
          ],
          private: %{req_llm_model: model("grok-4.3")}
        }

        body = request |> XAI.encode_body() |> ReqLLM.Test.Helpers.json_body()
        assert body["tools"] == expected
      end
    end

    test "keeps an explicit max_output_tokens over max_completion_tokens" do
      context = Context.new([Context.user("hi")])

      request = %Req.Request{
        options: [
          context: context,
          model: "grok-4.3",
          stream: false,
          xai_api_type: :responses,
          xai_tools: [%{type: "web_search"}],
          max_output_tokens: 100,
          max_completion_tokens: 999
        ],
        private: %{req_llm_model: model("grok-4.3")}
      }

      body = request |> XAI.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["max_output_tokens"] == 100
      assert body["tools"] == [%{"type" => "web_search"}]
    end

    test "attach_stream on the Responses API without tools sends no tools" do
      {:ok, request} =
        XAI.attach_stream(
          model("grok-4.3"),
          Context.new([Context.user("hi")]),
          [provider_options: [xai_api: :responses]],
          ReqLLM.Finch
        )

      body = ReqLLM.Test.Helpers.json_body(request)

      assert request.path == "/v1/responses"
      refute Map.has_key?(body, "tools")
    end
  end
end
