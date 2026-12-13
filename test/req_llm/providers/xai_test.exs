defmodule ReqLLM.Providers.XAITest do
  @moduledoc """
  Provider-level tests for xAI implementation.

  Tests the provider contract, capability detection, mode selection, and
  structured output infrastructure without making live API calls.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.XAI, async: false

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.XAI

  @test_schema [
    name: [type: :string, required: true],
    age: [type: :integer, required: true]
  ]

  test "image results keep PNG bytes, revised prompts and URLs in source order" do
    req = Request.new(options: [model: "wire"])
    item = %{"b64_json" => Base.encode64("bytes"), "url" => "ignored", "revised_prompt" => "p"}
    body = %{"id" => "upstream", "data" => [item, nil, %{"url" => "url"}]}

    assert {:ok, response} =
             XAI.ImagesAPI.decode_response(req, ReqLLM.HTTP.Response.new(body: body))

    assert <<"img_", _::binary-size(16)>> = response.id
    assert response.model == "wire"
    assert response.provider_meta == %{"xai" => %{"id" => "upstream"}}
    assert response.usage == %{image_usage: %{generated: %{count: 2}}}
    assert [response.message] == response.context.messages

    assert [
             %{
               type: :image,
               media_type: "image/png",
               data: "bytes",
               metadata: %{revised_prompt: "p"}
             },
             %{type: :image_url, url: "url"}
           ] = response.message.content
  end

  setup_all do
    compiled_schema = %{schema: @test_schema, name: "test_output"}
    {:ok, compiled_schema: compiled_schema}
  end

  describe "capability detection - supports_native_structured_outputs?/1" do
    test "returns false for legacy grok-2 models" do
      assert XAI.supports_native_structured_outputs?("grok-2") == false
      assert XAI.supports_native_structured_outputs?("grok-2-vision") == false
      assert XAI.supports_native_structured_outputs?("grok-2-1111") == false

      {:ok, model} = ReqLLM.model("xai:grok-2")
      refute XAI.supports_native_structured_outputs?(model)
    end

    test "returns true for grok-2-1212+ models" do
      assert XAI.supports_native_structured_outputs?("grok-2-1212")
      assert XAI.supports_native_structured_outputs?("grok-2-1213")
      assert XAI.supports_native_structured_outputs?("grok-2-vision-1212")

      {:ok, model} = ReqLLM.model("xai:grok-2-1212")
      assert XAI.supports_native_structured_outputs?(model)
    end

    test "returns true for grok-3+ models" do
      assert XAI.supports_native_structured_outputs?("grok-3")
      assert XAI.supports_native_structured_outputs?("grok-4")
      assert XAI.supports_native_structured_outputs?("grok-beta")
    end

    test "prefers metadata flag over heuristic when present" do
      model_with_flag_true = %LLMDB.Model{
        provider: :xai,
        id: "grok-2",
        capabilities: %{native_json_schema: true}
      }

      assert XAI.supports_native_structured_outputs?(model_with_flag_true)

      model_with_flag_false = %LLMDB.Model{
        provider: :xai,
        id: "grok-3",
        capabilities: %{native_json_schema: false}
      }

      refute XAI.supports_native_structured_outputs?(model_with_flag_false)
    end

    test "supports_strict_tools?/1 returns true for all models" do
      assert XAI.supports_strict_tools?(%LLMDB.Model{provider: :xai, id: "grok-2"})
      assert XAI.supports_strict_tools?("grok-3")
    end
  end

  describe "mode selection - determine_output_mode/2 with :auto" do
    test "selects :json_schema for modern models without other tools" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      assert XAI.determine_output_mode(model, []) == :json_schema

      {:ok, model_beta} = ReqLLM.model("xai:grok-beta")
      assert XAI.determine_output_mode(model_beta, []) == :json_schema

      {:ok, model_2_1212} = ReqLLM.model("xai:grok-2-1212")
      assert XAI.determine_output_mode(model_2_1212, []) == :json_schema
    end

    test "selects :tool_strict for legacy models" do
      {:ok, model} = ReqLLM.model("xai:grok-2")
      assert XAI.determine_output_mode(model, []) == :tool_strict
    end

    test "selects :tool_strict when other tools present" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      other_tool = %{name: "other_function"}
      opts = [tools: [other_tool]]
      assert XAI.determine_output_mode(model, opts) == :tool_strict
    end

    test "selects :json_schema with only structured_output tool" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      structured_tool = %{name: "structured_output"}
      opts = [tools: [structured_tool]]
      assert XAI.determine_output_mode(model, opts) == :json_schema
    end

    test "handles empty tools list" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      assert XAI.determine_output_mode(model, tools: []) == :json_schema
    end

    test "handles ReqLLM.Tool struct" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      tool_struct = %ReqLLM.Tool{
        name: "test_tool",
        description: "test",
        callback: fn _ -> {:ok, "result"} end
      }

      assert XAI.determine_output_mode(model, tools: [tool_struct]) == :tool_strict
    end
  end

  describe "mode selection - explicit mode override" do
    test "honors explicit :json_schema when supported" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      opts = [provider_options: [xai_structured_output_mode: :json_schema]]
      assert XAI.determine_output_mode(model, opts) == :json_schema
    end

    test "raises when explicit :json_schema on unsupported model" do
      {:ok, model} = ReqLLM.model("xai:grok-2")
      opts = [provider_options: [xai_structured_output_mode: :json_schema]]

      assert_raise ArgumentError, ~r/does not support :json_schema mode/, fn ->
        XAI.determine_output_mode(model, opts)
      end
    end

    test "honors explicit :tool_strict on any model" do
      {:ok, model_modern} = ReqLLM.model("xai:grok-3")
      opts = [provider_options: [xai_structured_output_mode: :tool_strict]]
      assert XAI.determine_output_mode(model_modern, opts) == :tool_strict

      {:ok, model_legacy} = ReqLLM.model("xai:grok-2")
      assert XAI.determine_output_mode(model_legacy, opts) == :tool_strict
    end

    test "raises on invalid explicit mode" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      opts = [provider_options: [xai_structured_output_mode: :invalid]]

      assert_raise ArgumentError, ~r/Invalid xai_structured_output_mode/, fn ->
        XAI.determine_output_mode(model, opts)
      end
    end
  end

  describe "xai_api routing override" do
    test "auto routes chat-only requests through /chat/completions" do
      {:ok, req} =
        XAI.prepare_request(:chat, "xai:grok-4.3", "hi", provider_options: [xai_api: :auto])

      assert req.private[:xai_api_type] == :chat
      assert req.url == "/chat/completions"
    end

    test "explicit :responses forces /responses without built-in tools" do
      {:ok, req} =
        XAI.prepare_request(:chat, "xai:grok-4.3", "hi", provider_options: [xai_api: :responses])

      assert req.private[:xai_api_type] == :responses
      assert req.url == "/responses"
    end

    test "explicit :chat overrides the built-in-tools auto upgrade" do
      {:ok, req} =
        XAI.prepare_request(:chat, "xai:grok-4.3", "hi",
          provider_options: [
            xai_api: :chat,
            xai_tools: [%{type: "web_search"}]
          ]
        )

      assert req.private[:xai_api_type] == :chat
      assert req.url == "/chat/completions"
    end

    test "auto still upgrades when built-in tools are present" do
      {:ok, req} =
        XAI.prepare_request(:chat, "xai:grok-4.3", "hi",
          provider_options: [xai_tools: [%{type: "web_search"}]]
        )

      assert req.private[:xai_api_type] == :responses
      assert req.url == "/responses"
    end

    test "non-streaming Responses API lookup uses xAI model metadata" do
      warning =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          {:ok, req} =
            XAI.prepare_request(:chat, "xai:grok-4.3", "hi",
              max_completion_tokens: 1024,
              xai_tools: [%{type: "web_search"}]
            )

          decoded = decoded_request_body(req)

          assert Enum.any?(decoded["tools"], fn tool -> tool["type"] == "web_search" end)
        end)

      refute warning =~ "Using unverified model: xai:grok-4.3"
      refute warning =~ "openai:grok-4.3"
    end

    test "streaming Responses API lookup uses xAI model metadata" do
      warning =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          {:ok, model} = ReqLLM.model("xai:grok-4.3")
          context = Context.new([Context.user("hi")])

          {:ok, request} =
            XAI.prepare_request(
              :chat,
              model,
              context,
              stream: true,
              max_completion_tokens: 1024,
              xai_tools: [%{type: "web_search"}]
            )

          decoded = decoded_request_body(request)

          assert Enum.any?(decoded["tools"], fn tool -> tool["type"] == "web_search" end)
        end)

      refute warning =~ "Using unverified model: xai:grok-4.3"
      refute warning =~ "openai:grok-4.3"
    end

    test "streaming strips internal xai_api_type from prepared request options" do
      {:ok, model} = ReqLLM.model("xai:grok-4.3")
      context = Context.new([Context.user("hi")])

      processed =
        ReqLLM.Provider.Options.process_stream!(XAI, :chat, model, context, xai_api_type: :chat)

      refute Keyword.has_key?(processed, :xai_api_type)
      assert processed[:stream] == true

      assert {:ok, request} =
               XAI.prepare_request(:chat, model, context,
                 stream: true,
                 provider_options: [xai_api: :chat]
               )

      assert Request.build_uri(request).path == "/v1/chat/completions"
    end

    test "streaming normalizes translated reasoning effort from prepared request options" do
      {:ok, model} = ReqLLM.model("xai:grok-4.3")
      context = Context.new([Context.user("hi")])

      assert {:ok, request} =
               XAI.prepare_request(:chat, model, context, stream: true, reasoning_effort: "low")

      body = decoded_request_body(request)
      assert body["reasoning_effort"] == "low"
    end
  end

  describe "mode selection - response_format forcing" do
    test "forces :json_schema when response_format has json_schema" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      opts = [response_format: %{json_schema: %{name: "test"}}]
      assert XAI.determine_output_mode(model, opts) == :json_schema
    end

    test "forces :json_schema even with other tools present" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      other_tool = %{name: "other_function"}

      opts = [
        response_format: %{json_schema: %{name: "test"}},
        tools: [other_tool]
      ]

      assert XAI.determine_output_mode(model, opts) == :json_schema
    end

    test "does not force json_schema for response_format without json_schema" do
      {:ok, model} = ReqLLM.model("xai:grok-2")
      opts = [response_format: %{type: "json_object"}]
      assert XAI.determine_output_mode(model, opts) == :tool_strict
    end
  end

  describe "prepare_request(:object) - routing" do
    test "routes to json_schema for grok-3", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data", compiled_schema: schema)

      provider_options = request.private[:options][:provider_options] || []
      assert Keyword.has_key?(provider_options, :response_format)
      assert provider_options[:response_format][:type] == "json_schema"
      refute Keyword.has_key?(request.private[:options], :tools)
    end

    test "routes to tool_strict for grok-2", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-2", "Generate data", compiled_schema: schema)

      tools = request.private[:options][:tools]
      assert is_list(tools)
      assert Enum.any?(tools, &(&1.name == "structured_output"))
    end

    test "routes to tool_strict when other tools present", %{compiled_schema: schema} do
      other_tool = %ReqLLM.Tool{
        name: "other_tool",
        description: "test",
        callback: fn _ -> {:ok, "result"} end
      }

      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          tools: [other_tool]
        )

      tools = request.private[:options][:tools]
      assert length(tools) == 2
      assert Enum.any?(tools, &(&1.name == "structured_output"))
      assert Enum.any?(tools, &(&1.name == "other_tool"))
    end

    test "honors explicit mode overrides", %{compiled_schema: schema} do
      {:ok, request_json} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          provider_options: [xai_structured_output_mode: :json_schema]
        )

      provider_options = request_json.private[:options][:provider_options] || []
      assert Keyword.has_key?(provider_options, :response_format)

      {:ok, request_tool} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          provider_options: [xai_structured_output_mode: :tool_strict]
        )

      tools = request_tool.private[:options][:tools]
      assert Enum.any?(tools, &(&1.name == "structured_output"))
    end
  end

  describe "json_schema request structure" do
    test "requests a strict object schema without tools", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data", compiled_schema: schema)

      provider_options = request.private[:options][:provider_options]
      response_format = provider_options[:response_format]

      assert response_format[:type] == "json_schema"
      assert response_format[:json_schema][:name] == "test_output"
      assert response_format[:json_schema][:strict] == true
      assert response_format[:json_schema][:schema]["type"] == "object"
      assert provider_options[:parallel_tool_calls] == false

      refute Keyword.has_key?(request.private[:options], :tools)
      refute Keyword.has_key?(request.private[:options], :tool_choice)

      assert request.private[:operation] == :object
    end

    test "preserves other options", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          max_tokens: 1000,
          temperature: 0.5
        )

      opts = request.private[:options]
      max_tokens = opts[:max_completion_tokens] || opts[:max_tokens]

      assert max_tokens == 1000
      assert opts[:temperature] == 0.5
    end
  end

  describe "tool_strict request structure" do
    test "requires structured_output in strict mode with parallel calls disabled", %{
      compiled_schema: schema
    } do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-4.20-0309-non-reasoning", "Generate data",
          compiled_schema: schema,
          provider_options: [xai_structured_output_mode: :tool_strict]
        )

      tools = request.private[:options][:tools]
      structured_tool = Enum.find(tools, &(&1.name == "structured_output"))

      assert structured_tool
      assert structured_tool.strict == true

      tool_choice = request.private[:options][:tool_choice]
      assert tool_choice[:type] == "function"
      assert tool_choice[:function][:name] == "structured_output"

      provider_options = request.private[:options][:provider_options]
      assert provider_options[:parallel_tool_calls] == false
    end

    test "preserves existing tools", %{compiled_schema: schema} do
      other_tool = %ReqLLM.Tool{
        name: "other_tool",
        description: "test",
        callback: fn _ -> {:ok, "result"} end
      }

      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-4.20-0309-non-reasoning", "Generate data",
          compiled_schema: schema,
          provider_options: [xai_structured_output_mode: :tool_strict],
          tools: [other_tool]
        )

      tools = request.private[:options][:tools]
      assert length(tools) == 2
      assert Enum.any?(tools, &(&1.name == "structured_output"))
      assert Enum.any?(tools, &(&1.name == "other_tool"))
    end
  end

  describe "token limit enforcement" do
    test "sets default max_tokens from model output limit when not specified", %{
      compiled_schema: schema
    } do
      {:ok, model} = ReqLLM.model("xai:grok-4.3")

      {:ok, request} =
        XAI.prepare_request(:object, model, "Generate data", compiled_schema: schema)

      opts = request.private[:options]
      max_tokens = opts[:max_completion_tokens] || opts[:max_tokens]
      assert max_tokens == model.limits.output
    end

    test "enforces minimum 200 tokens", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          max_tokens: 50
        )

      opts = request.private[:options]
      max_tokens = opts[:max_completion_tokens] || opts[:max_tokens]
      assert max_tokens >= 200
    end

    test "preserves adequate max_tokens value", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: schema,
          max_tokens: 2048
        )

      opts = request.private[:options]
      max_tokens = opts[:max_completion_tokens] || opts[:max_tokens]
      assert max_tokens == 2048
    end
  end

  describe "schema naming" do
    test "uses schema name from compiled_schema", %{compiled_schema: schema} do
      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data", compiled_schema: schema)

      provider_options = request.private[:options][:provider_options] || []
      json_schema = provider_options[:response_format][:json_schema]
      assert json_schema[:name] == "test_output"
    end

    test "defaults to output_schema when name not provided" do
      compiled_schema_no_name = %{schema: @test_schema}

      {:ok, request} =
        XAI.prepare_request(:object, "xai:grok-3", "Generate data",
          compiled_schema: compiled_schema_no_name
        )

      provider_options = request.private[:options][:provider_options] || []
      json_schema = provider_options[:response_format][:json_schema]
      assert json_schema[:name] == "output_schema"
    end
  end

  describe "request preparation & pipeline wiring" do
    test "prepare_request creates versioned request for :image" do
      {:ok, request} = XAI.prepare_request(:image, "xai:grok-imagine-image", "red square", [])

      assert %Request{} = request
      assert request.url == "/images/generations"
      assert request.base_url == "https://api.x.ai/v1"
      assert request.method == :post
    end

    test "rejects unsupported operations" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      context = context_fixture()

      {:error, error} = XAI.prepare_request(:embedding, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "operation: :embedding not supported"
    end
  end

  describe "body encoding" do
    test "build_body with response_format" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      context = context_fixture()

      body =
        XAI.build_body(:chat, model, context,
          stream: false,
          response_format: %{type: "json_object"}
        )

      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["response_format"] == %{"type" => "json_object"}
    end

    test "build_body with xAI-specific options" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      context = context_fixture()

      body =
        XAI.build_body(:chat, model, context,
          xai_api: :chat,
          parallel_tool_calls: false,
          max_completion_tokens: 1024,
          reasoning_effort: "low",
          xai_tools: [%{type: "web_search"}]
        )

      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["parallel_tool_calls"] == false
      assert decoded["max_completion_tokens"] == 1024
      assert decoded["reasoning_effort"] == "low"
      assert Enum.any?(decoded["tools"], fn tool -> tool["type"] == "web_search" end)
    end
  end

  describe "translate_options" do
    test "translates max_tokens to max_completion_tokens with warning" do
      {:ok, model} = ReqLLM.model("xai:grok-4")
      opts = [temperature: 0.7, max_tokens: 1000]
      {translated_opts, warnings} = XAI.translate_options(:chat, model, opts)

      assert Keyword.get(translated_opts, :max_completion_tokens) == 1000
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 1
      assert hd(warnings) =~ "max_completion_tokens"
    end

    test "handles web_search_options -> xai_tools alias" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      opts = [web_search_options: %{mode: "auto"}]
      {translated_opts, warnings} = XAI.translate_options(:chat, model, opts)

      xai_tools = Keyword.get(translated_opts, :xai_tools, [])
      assert Enum.any?(xai_tools, fn tool -> tool["type"] == "web_search" end)
      refute Keyword.has_key?(translated_opts, :web_search_options)
      assert length(warnings) == 1
    end

    test "removes unsupported parameters with warnings" do
      {:ok, model} = ReqLLM.model("xai:grok-3")
      opts = [temperature: 0.7, logit_bias: %{"123" => 10}, service_tier: "auto"]
      {translated_opts, warnings} = XAI.translate_options(:chat, model, opts)

      refute Keyword.has_key?(translated_opts, :logit_bias)
      refute Keyword.has_key?(translated_opts, :service_tier)
      assert Keyword.get(translated_opts, :temperature) == 0.7
      assert length(warnings) == 2
    end

    test "drops stop, presence_penalty and frequency_penalty on reasoning models" do
      opts = [temperature: 0.7, stop: ["END"], presence_penalty: 0.5, frequency_penalty: 0.5]

      for id <- ["grok-4", "grok-4.20-0309-reasoning", "grok-3-mini"] do
        {:ok, model} = ReqLLM.model("xai:#{id}")
        {translated_opts, warnings} = XAI.translate_options(:chat, model, opts)

        refute Keyword.has_key?(translated_opts, :stop)
        refute Keyword.has_key?(translated_opts, :presence_penalty)
        refute Keyword.has_key?(translated_opts, :frequency_penalty)
        assert Keyword.get(translated_opts, :temperature) == 0.7
        assert "stop is not supported by #{id} and will be ignored" in warnings
        assert length(warnings) == 3
      end
    end

    test "keeps stop and penalties on models that are not reasoning models" do
      opts = [stop: ["END"], presence_penalty: 0.5, frequency_penalty: 0.5]

      for id <- ["grok-3", "grok-4.20-0309-non-reasoning"] do
        {:ok, model} = ReqLLM.model("xai:#{id}")
        {translated_opts, warnings} = XAI.translate_options(:chat, model, opts)

        assert Keyword.get(translated_opts, :stop) == ["END"]
        assert Keyword.get(translated_opts, :presence_penalty) == 0.5
        assert Keyword.get(translated_opts, :frequency_penalty) == 0.5
        assert warnings == []
      end
    end

    test "validates reasoning_effort model compatibility" do
      {:ok, grok_3_mini} = ReqLLM.model("xai:grok-3-mini")
      opts = [reasoning_effort: "high"]
      {translated_opts, warnings} = XAI.translate_options(:chat, grok_3_mini, opts)

      assert Keyword.get(translated_opts, :reasoning_effort) == "high"
      assert warnings == []

      {:ok, grok_4} = ReqLLM.model("xai:grok-4")
      {translated_opts, warnings} = XAI.translate_options(:chat, grok_4, opts)

      assert Keyword.get(translated_opts, :reasoning_effort) == "high"
      assert warnings == []

      {:ok, grok_420} = ReqLLM.model("xai:grok-4.20-0309-reasoning")
      {translated_opts, warnings} = XAI.translate_options(:chat, grok_420, opts)

      refute Keyword.has_key?(translated_opts, :reasoning_effort)

      assert warnings == [
               "reasoning_effort is not supported by grok-4.20-0309-reasoning and will be ignored"
             ]
    end
  end

  describe "attachment validation" do
    test "accepts image attachments" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = XAI.prepare_request(:chat, model, context, [])
    end

    test "accepts jpeg, gif, and webp attachments" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      for mime <- ~w(image/jpeg image/gif image/webp) do
        part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image", mime)
        message = %ReqLLM.Message{role: :user, content: [part]}
        context = %ReqLLM.Context{messages: [message]}

        assert {:ok, _request} = XAI.prepare_request(:chat, model, context, [])
      end
    end

    test "rejects PDF attachments with clear error" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      pdf_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "doc.pdf", "application/pdf")
      message = %ReqLLM.Message{role: :user, content: [pdf_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = XAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "only supports image attachments"
      assert error.parameter =~ "application/pdf"
      assert error.parameter =~ "Anthropic or Google"
    end

    test "rejects text file attachments" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      text_part = ReqLLM.Message.ContentPart.file("content", "file.txt", "text/plain")
      message = %ReqLLM.Message{role: :user, content: [text_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = XAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "text/plain"
    end

    test "allows mixed text and image content" do
      {:ok, model} = ReqLLM.model("xai:grok-3")

      text_part = ReqLLM.Message.ContentPart.text("Describe this image")
      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [text_part, image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = XAI.prepare_request(:chat, model, context, [])
    end
  end

  describe "context validation" do
  end

  test "web search usage counts calls first and falls back to sources from either API" do
    for key <- ~w(web_search SERVER_SIDE_TOOL_WEB_SEARCH x_search SERVER_SIDE_TOOL_X_SEARCH) do
      body = %{"server_side_tool_usage" => %{key => 3}, "usage" => %{}}

      assert {:ok, %{tool_usage: %{web_search: %{count: 3, unit: :source}}}} =
               XAI.extract_usage(body, nil)
    end

    usage = %{
      "num_sources_used" => 4,
      "server_side_tool_usage_details" => %{"web_search_calls" => 2}
    }

    assert {:ok, %{tool_usage: %{web_search: %{count: 2, unit: :call}}}} =
             XAI.extract_usage(%{"usage" => usage}, nil)
  end

  test "the stream decoder distinguishes chat deltas from Responses events" do
    model = %LLMDB.Model{id: "grok-4", provider: :xai}
    chat = %{data: %{"choices" => [%{"delta" => %{"content" => "hi"}}]}}
    assert [%{type: :content, text: "hi"}] = XAI.decode_stream_event(chat, model)
    event = "response.output_text.delta"

    for packet <- [
          %{event: event, data: %{"delta" => "hi"}},
          %{data: %{"type" => event, "delta" => "hi"}}
        ] do
      assert [%{type: :content, text: "hi"}] = XAI.decode_stream_event(packet, model)
    end

    assert {:error, %ReqLLM.Error.API.Response{status: 400, response_body: "bad"}} =
             XAI.decode_response(http_request(), http_response(400, "bad"))
  end
end
