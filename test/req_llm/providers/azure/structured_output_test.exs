defmodule ReqLLM.Providers.Azure.StructuredOutputTest do
  @moduledoc """
  Checks Azure object requests, schema serialization and cross-family options.
  OpenAI requests use a non-strict tool unless the caller selects :tool_strict.
  Claude requests use the Anthropic tool format.
  """

  use ExUnit.Case, async: false

  setup_all do
    if ReqLLM.Test.CatalogFixture.installed_models?() do
      models =
        ~w(gpt-4o gpt-4o-mini gpt-4.1 o1)
        |> Enum.map(&ReqLLM.Test.AzureModelHelpers.responses_model/1)
        |> Enum.reject(&LLMDB.allowed?/1)

      ReqLLM.Test.CatalogFixture.install!(:req_llm_azure_capability_fixtures, models)
    end

    :ok
  end

  import ExUnit.CaptureLog
  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1, http_response: 2]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Tool

  @object_schema %{
    "type" => "object",
    "properties" => %{
      "filename" => %{"type" => "string"},
      "pages" => %{"type" => "integer"},
      "meta" => %{
        "type" => "object",
        "properties" => %{"owner" => %{"type" => "string"}}
      }
    },
    "required" => ["filename"]
  }

  defp object_model(protocol) do
    LLMDB.Model.new!(%{
      provider: :azure,
      id: "gpt-4o",
      extra: %{wire: %{protocol: protocol}}
    })
  end

  defp prepare_object(protocol, extra_opts) when is_binary(protocol) do
    prepare_object(object_model(protocol), extra_opts)
  end

  defp prepare_object(%LLMDB.Model{} = model, extra_opts) do
    {:ok, request} =
      Azure.prepare_request(
        :object,
        model,
        "Return the filename.",
        [
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: model.id,
          compiled_schema: %{schema: @object_schema}
        ] ++ extra_opts
      )

    request
  end

  @strict_mode [provider_options: [openai_structured_output_mode: :tool_strict]]

  describe "OpenAI model structured output" do
    test "Azure uses tool-based structured output for OpenAI models" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")

      schema = [
        name: [type: :string, required: true],
        age: [type: :pos_integer, required: true]
      ]

      compiled_schema = %{schema: schema}

      {:ok, request} =
        Azure.prepare_request(
          :object,
          model,
          "Generate a person",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-deployment",
          compiled_schema: compiled_schema
        )

      assert %Request{} = request

      tools = Request.get_private(request, :options)[:tools]
      assert is_list(tools)
      assert Enum.any?(tools, &(&1.name == "structured_output"))
    end

    test "the OpenAI formatter omits response_format when none is requested" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      opts = [
        stream: false,
        provider_options: []
      ]

      body = Azure.OpenAI.format_request("gpt-4o", context, opts)

      assert Map.has_key?(body, :messages)
      refute Map.has_key?(body, :response_format)
    end
  end

  describe "Tool serialization for OpenAI models" do
    test "tool with strict: false does not include strict in body" do
      {:ok, _model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      tool =
        Tool.new!(
          name: "test_tool",
          description: "Test tool",
          parameter_schema: [location: [type: :string, required: true]],
          callback: fn _ -> {:ok, %{}} end
        )

      body = Azure.OpenAI.format_request("gpt-4o", context, tools: [tool], stream: false)

      tool_schema = hd(body[:tools])
      refute Map.has_key?(tool_schema["function"], "strict")
    end

    test "tool with strict: true includes strict in body" do
      {:ok, _model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      tool =
        Tool.new!(
          name: "test_tool",
          description: "Test tool",
          parameter_schema: [location: [type: :string, required: true]],
          callback: fn _ -> {:ok, %{}} end
        )

      tool = %{tool | strict: true}
      body = Azure.OpenAI.format_request("gpt-4o", context, tools: [tool], stream: false)

      tool_schema = hd(body[:tools])
      assert tool_schema["function"]["strict"] == true
    end
  end

  describe "Claude model structured output" do
    test "json_schema response_format is warned and removed" do
      model = %LLMDB.Model{
        id: "claude-3-5-sonnet-20241022",
        provider: :azure,
        capabilities: %{}
      }

      opts = [response_format: %{type: "json_schema", json_schema: %{}}]

      log =
        capture_log(fn ->
          {translated, _warnings} = Azure.Anthropic.pre_validate_options(:chat, model, opts)
          refute Keyword.has_key?(translated, :response_format)
        end)

      assert log =~ "response_format with json_schema is not supported"
      assert log =~ "Claude models on Azure"
    end

    test "tool-based structured output works for Claude models" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Generate a person profile")])

      tool =
        Tool.new!(
          name: "structured_output",
          description: "Generate structured output",
          parameter_schema: [
            name: [type: :string, required: true],
            age: [type: :pos_integer, required: true]
          ],
          callback: fn _ -> {:ok, %{}} end
        )

      opts = [
        stream: false,
        tools: [tool],
        tool_choice: %{type: "tool", name: "structured_output"}
      ]

      body = Azure.Anthropic.format_request("claude-3-5-sonnet-20241022", context, opts)

      assert length(body.tools) == 1
      assert hd(body.tools).name == "structured_output"
      assert body.tool_choice == %{type: "tool", name: "structured_output"}
    end
  end

  describe "structured output via prepare_request :object operation" do
    test "uses tool-based approach for Claude models" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      schema = [
        name: [type: :string, required: true],
        age: [type: :pos_integer, required: true]
      ]

      compiled_schema = %{schema: schema}

      {:ok, request} =
        Azure.prepare_request(
          :object,
          model,
          "Generate a person",
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-deployment",
          compiled_schema: compiled_schema
        )

      assert %Request{} = request
      body = decoded_request_body(request)
      assert body["tool_choice"] == %{"type" => "tool", "name" => "structured_output"}
      assert [%{"name" => "structured_output", "input_schema" => schema}] = body["tools"]
      assert Enum.sort(schema["required"]) == ["age", "name"]
    end
  end

  describe "openai_structured_output_mode :tool_strict on prepare_request :object" do
    defp assert_strict_parameters(parameters) do
      assert Enum.sort(parameters["required"]) == ["filename", "meta", "pages"]
      assert parameters["additionalProperties"] == false

      meta = parameters["properties"]["meta"]
      assert meta["required"] == ["owner"]
      assert meta["additionalProperties"] == false
    end

    test "default request keeps the non-strict tool and omits parallel_tool_calls" do
      body = prepare_object("openai_chat", []) |> decoded_request_body()

      [tool] = body["tools"]
      refute Map.has_key?(tool["function"], "strict")
      assert tool["function"]["parameters"]["required"] == ["filename"]
      refute Map.has_key?(tool["function"]["parameters"], "additionalProperties")
      refute Map.has_key?(body, "parallel_tool_calls")
    end

    test "other mode values keep the non-strict tool" do
      for mode <- [:auto, :json_schema] do
        request =
          prepare_object("openai_chat", provider_options: [openai_structured_output_mode: mode])

        body = decoded_request_body(request)
        [tool] = body["tools"]
        refute Map.has_key?(tool["function"], "strict")
        refute Map.has_key?(body, "parallel_tool_calls")
      end
    end

    test "Chat Completions sends a strict tool and parallel_tool_calls false" do
      body = prepare_object("openai_chat", @strict_mode) |> decoded_request_body()

      [tool] = body["tools"]
      assert tool["function"]["strict"] == true
      assert_strict_parameters(tool["function"]["parameters"])
      assert body["parallel_tool_calls"] == false

      assert body["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "structured_output"}
             }
    end

    test "Responses API sends a strict tool and parallel_tool_calls false" do
      body = prepare_object("openai_responses", @strict_mode) |> decoded_request_body()

      [tool] = body["tools"]
      assert tool["strict"] == true
      assert_strict_parameters(tool["parameters"])
      assert body["parallel_tool_calls"] == false
    end

    test "the top-level option behaves like provider_options" do
      body =
        prepare_object("openai_chat", openai_structured_output_mode: :tool_strict)
        |> decoded_request_body()

      [tool] = body["tools"]
      assert tool["function"]["strict"] == true
      assert body["parallel_tool_calls"] == false
    end

    test "map provider_options support strict mode" do
      provider_options = [
        %{openai_structured_output_mode: :tool_strict},
        %{"openai_structured_output_mode" => :tool_strict},
        %{azure: %{openai_structured_output_mode: :tool_strict}},
        %{"azure" => %{"openai_structured_output_mode" => :tool_strict}}
      ]

      for options <- provider_options do
        body = prepare_object("openai_chat", provider_options: options) |> decoded_request_body()

        [tool] = body["tools"]
        assert tool["function"]["strict"] == true
        assert body["parallel_tool_calls"] == false
      end
    end

    defp stream_body(protocol, extra_opts) do
      protocol
      |> prepare_object([{:stream, true} | extra_opts])
      |> decoded_request_body()
    end

    test "streaming Chat Completions sends a strict tool and parallel_tool_calls false" do
      body = stream_body("openai_chat", @strict_mode)

      [tool] = body["tools"]
      assert tool["function"]["strict"] == true
      assert_strict_parameters(tool["function"]["parameters"])
      assert body["parallel_tool_calls"] == false

      assert body["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "structured_output"}
             }
    end

    test "streaming Responses API sends a strict tool and parallel_tool_calls false" do
      body = stream_body("openai_responses", @strict_mode)

      [tool] = body["tools"]
      assert tool["strict"] == true
      assert_strict_parameters(tool["parameters"])
      assert body["parallel_tool_calls"] == false
    end

    test "streaming without the option keeps the non-strict tool" do
      body = stream_body("openai_chat", [])

      [tool] = body["tools"]
      refute Map.has_key?(tool["function"], "strict")
      assert tool["function"]["parameters"]["required"] == ["filename"]
      refute Map.has_key?(body, "parallel_tool_calls")
    end

    test "decodes the structured_output tool call from a strict request" do
      request = prepare_object("openai_chat", @strict_mode)

      response_body = %{
        "id" => "chatcmpl-1",
        "object" => "chat.completion",
        "model" => "gpt-4o",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{
                    "name" => "structured_output",
                    "arguments" => Jason.encode!(%{"filename" => "report.pdf", "pages" => nil})
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      }

      assert {:ok, %ReqLLM.Response{} = response} =
               Azure.decode_response(request, http_response(200, response_body))

      assert ReqLLM.Response.object(response) == %{"filename" => "report.pdf", "pages" => nil}
    end
  end

  describe "map-based parameter schemas" do
    test "map schema passes through correctly for Azure OpenAI" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      json_schema = %{
        "type" => "object",
        "properties" => %{
          "location" => %{"type" => "string", "description" => "City name"}
        },
        "required" => ["location"],
        "additionalProperties" => false
      }

      tool =
        Tool.new!(
          name: "get_weather",
          description: "Get weather information",
          parameter_schema: json_schema,
          callback: fn _ -> {:ok, %{}} end
        )

      body = Azure.OpenAI.format_request("gpt-4o", context, tools: [tool], stream: false)

      tool_params = hd(body[:tools])["function"]["parameters"]
      assert tool_params["type"] == "object"
      assert tool_params["properties"]["location"]["type"] == "string"
    end
  end

  describe "capability detection for OpenAI models on Azure" do
    test "gpt-4o has tools enabled" do
      assert {:ok, model} = ReqLLM.model("azure:gpt-4o")
      assert get_in(model.capabilities, [:tools, :enabled]) == true
    end

    test "gpt-4o-mini has tools enabled" do
      assert {:ok, model} = ReqLLM.model("azure:gpt-4o-mini")
      assert get_in(model.capabilities, [:tools, :enabled]) == true
    end

    test "gpt-4.1 has tools enabled" do
      assert {:ok, model} = ReqLLM.model("azure:gpt-4.1")
      assert get_in(model.capabilities, [:tools, :enabled]) == true
    end

    test "o1 supports reasoning" do
      assert {:ok, model} = ReqLLM.model("azure:o1")
      assert get_in(model.capabilities, [:reasoning, :enabled]) == true
    end

    test "gpt-4o does not have reasoning enabled" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      refute get_in(model.capabilities, [:reasoning, :enabled]) == true
    end
  end

  describe "mode determination for OpenAI models on Azure" do
    setup do
      model = %LLMDB.Model{
        id: "gpt-4o-2024-08-06",
        provider: :azure,
        capabilities: %{json: %{schema: true}, tools: %{strict: true, enabled: true}}
      }

      %{model: model}
    end

    test "auto keeps a non-strict tool on a schema-capable model", %{model: model} do
      body =
        prepare_object(model, provider_options: [openai_structured_output_mode: :auto])
        |> decoded_request_body()

      assert [%{"function" => %{"name" => "structured_output"} = tool}] = body["tools"]
      refute Map.has_key?(tool, "strict")
      refute Map.has_key?(body, "response_format")
    end

    test "auto preserves caller tools and selects the non-strict schema tool", %{model: model} do
      other =
        Tool.new!(
          name: "other_tool",
          description: "Test tool",
          parameter_schema: [],
          callback: fn _ -> {:ok, %{}} end
        )

      body =
        prepare_object(model,
          tools: [other],
          provider_options: [openai_structured_output_mode: :auto]
        )
        |> decoded_request_body()

      assert [%{"function" => schema}, %{"function" => caller}] = body["tools"]
      assert schema["name"] == "structured_output"
      refute Map.has_key?(schema, "strict")
      assert caller["name"] == "other_tool"
      assert body["tool_choice"]["function"]["name"] == "structured_output"
      refute Map.has_key?(body, "response_format")
    end

    for mode <- [:auto, :json_schema] do
      test "#{mode} keeps the non-strict tool for Azure GPT-4.1" do
        model = ReqLLM.model!("azure:gpt-4.1")

        body =
          prepare_object(model, provider_options: [openai_structured_output_mode: unquote(mode)])
          |> decoded_request_body()

        assert [%{"name" => "structured_output", "strict" => false}] = body["tools"]
        refute Map.has_key?(body, "response_format")
        refute get_in(body, ["text", "format"])
      end
    end

    test "explicit strict mode takes precedence on a schema-capable model", %{model: model} do
      body = prepare_object(model, @strict_mode) |> decoded_request_body()
      assert [%{"function" => %{"name" => "structured_output", "strict" => true}}] = body["tools"]
      assert body["parallel_tool_calls"] == false
      refute Map.has_key?(body, "response_format")
    end
  end

  describe "mode determination for Claude models on Azure" do
    for id <- ["claude-3-5-sonnet-20241022", "claude-3-opus-20240229"] do
      test "#{id} requests structured output through an Anthropic tool" do
        model =
          ReqLLM.Test.AzureModelHelpers.chat_model(unquote(id),
            capabilities: %{chat: true, tools: %{enabled: true}}
          )

        body = prepare_object(model, []) |> decoded_request_body()

        assert [%{"name" => "structured_output", "input_schema" => schema}] = body["tools"]
        assert schema["properties"]["filename"] == %{"type" => "string"}
        assert body["tool_choice"] == %{"type" => "tool", "name" => "structured_output"}
        refute Map.has_key?(body, "response_format")
        refute Map.has_key?(body, "output_config")
      end
    end

    test "json_schema mode is rejected for Claude on Azure" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      opts = [response_format: %{type: "json_schema", json_schema: %{}}]

      log =
        capture_log(fn ->
          {translated, _warnings} = Azure.Anthropic.pre_validate_options(:chat, model, opts)
          refute Keyword.has_key?(translated, :response_format)
        end)

      assert log =~ "response_format with json_schema is not supported"
      assert log =~ "Claude models on Azure"
    end

    test "json_schema via provider_options is also rejected" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      opts = [provider_options: [response_format: %{type: "json_schema", json_schema: %{}}]]

      log =
        capture_log(fn ->
          {translated, _warnings} = Azure.Anthropic.pre_validate_options(:chat, model, opts)
          provider_opts = Keyword.get(translated, :provider_options, [])
          refute Keyword.has_key?(provider_opts, :response_format)
        end)

      assert log =~ "response_format with json_schema is not supported"
    end
  end

  describe "complex map-based parameter schemas" do
    test "complex JSON Schema with oneOf passes through for OpenAI models" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      complex_schema = %{
        "type" => "object",
        "properties" => %{
          "filter" => %{
            "oneOf" => [
              %{"type" => "string"},
              %{
                "type" => "object",
                "properties" => %{
                  "field" => %{"type" => "string"},
                  "operator" => %{"type" => "string", "enum" => ["eq", "ne", "gt", "lt"]},
                  "value" => %{}
                },
                "required" => ["field", "operator", "value"]
              }
            ]
          },
          "timestamp" => %{
            "type" => "string",
            "format" => "date-time"
          }
        },
        "required" => ["filter"]
      }

      tool =
        Tool.new!(
          name: "advanced_search",
          description: "Search with complex filters",
          parameter_schema: complex_schema,
          callback: fn _ -> {:ok, []} end
        )

      body = Azure.OpenAI.format_request("gpt-4o", context, tools: [tool], stream: false)

      tool_params = hd(body[:tools])["function"]["parameters"]
      assert tool_params["properties"]["filter"]["oneOf"]
      assert tool_params["properties"]["timestamp"]["format"] == "date-time"
    end

    test "map schema with strict mode includes strict field" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      json_schema = %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string"}
        },
        "required" => ["query"],
        "additionalProperties" => false
      }

      tool =
        Tool.new!(
          name: "search",
          description: "Search",
          parameter_schema: json_schema,
          strict: true,
          callback: fn _ -> {:ok, %{}} end
        )

      body = Azure.OpenAI.format_request("gpt-4o", context, tools: [tool], stream: false)

      tool_schema = hd(body[:tools])
      assert tool_schema["function"]["strict"] == true
    end

    test "map schema passes through for Claude models on Azure" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      json_schema = %{
        "type" => "object",
        "properties" => %{
          "location" => %{"type" => "string"}
        },
        "required" => ["location"]
      }

      tool =
        Tool.new!(
          name: "get_weather",
          description: "Get weather",
          parameter_schema: json_schema,
          callback: fn _ -> {:ok, %{}} end
        )

      body =
        Azure.Anthropic.format_request(
          "claude-3-5-sonnet-20241022",
          context,
          tools: [tool],
          stream: false
        )

      tool_schema = hd(body.tools)
      assert tool_schema.input_schema == json_schema
    end

    test "equivalent keyword and map schemas produce same output for OpenAI" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      keyword_tool =
        Tool.new!(
          name: "test_kw",
          description: "Test",
          parameter_schema: [
            name: [type: :string, required: true, doc: "Name field"],
            age: [type: :integer, doc: "Age field"]
          ],
          callback: fn _ -> {:ok, %{}} end
        )

      map_schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "description" => "Name field"},
          "age" => %{"type" => "integer", "description" => "Age field"}
        },
        "required" => ["name"],
        "additionalProperties" => false
      }

      map_tool =
        Tool.new!(
          name: "test_map",
          description: "Test",
          parameter_schema: map_schema,
          callback: fn _ -> {:ok, %{}} end
        )

      kw_body =
        Azure.OpenAI.format_request("gpt-4o", context, tools: [keyword_tool], stream: false)

      map_body = Azure.OpenAI.format_request("gpt-4o", context, tools: [map_tool], stream: false)

      kw_params = hd(kw_body[:tools])["function"]["parameters"]
      map_params = hd(map_body[:tools])["function"]["parameters"]

      assert Map.delete(kw_params, "propertyOrdering") == map_params
      assert kw_params["propertyOrdering"] == ["name", "age"]
    end
  end

  describe "cross-family option validation" do
    for mode <- [:json_schema, :tool_strict] do
      test "OpenAI #{mode} leaves the Claude object request unchanged" do
        model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")
        opts = [provider_options: [openai_structured_output_mode: unquote(mode)]]
        {translated, _warnings} = Azure.Anthropic.pre_validate_options(:chat, model, opts)
        expected = prepare_object(model, []) |> decoded_request_body()

        assert [%{"name" => "structured_output"}] = expected["tools"]
        assert decoded_request_body(prepare_object(model, translated)) == expected
      end
    end

    test "service_tier warns for Claude models" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      opts = [provider_options: [service_tier: "priority"]]

      log =
        capture_log(fn ->
          {translated, _warnings} = Azure.Anthropic.pre_validate_options(:chat, model, opts)
          provider_opts = Keyword.get(translated, :provider_options, [])
          refute Keyword.has_key?(provider_opts, :service_tier)
        end)

      assert log =~ "service_tier is an OpenAI-specific option"
    end

    test "openai_parallel_tool_calls is only applied for OpenAI models" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      tool =
        Tool.new!(
          name: "test_tool",
          description: "Test",
          parameter_schema: [x: [type: :string]],
          callback: fn _ -> {:ok, %{}} end
        )

      openai_body =
        Azure.OpenAI.format_request(
          "gpt-4o",
          context,
          tools: [tool],
          stream: false,
          provider_options: [openai_parallel_tool_calls: true]
        )

      assert openai_body[:parallel_tool_calls] == true

      claude_body =
        Azure.Anthropic.format_request(
          "claude-3-5-sonnet-20241022",
          context,
          tools: [tool],
          stream: false
        )

      refute Map.has_key?(claude_body, :parallel_tool_calls)
    end
  end

  describe "response_format handling" do
    test "json_object format works for OpenAI models on Azure" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      opts = [
        stream: false,
        provider_options: [response_format: %{type: "json_object"}]
      ]

      body = Azure.OpenAI.format_request("gpt-4o", context, opts)

      assert body[:response_format] == %{type: "json_object"}
    end

    test "text format works for OpenAI models on Azure" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      opts = [
        stream: false,
        provider_options: [response_format: %{type: "text"}]
      ]

      body = Azure.OpenAI.format_request("gpt-4o", context, opts)

      assert body[:response_format] == %{type: "text"}
    end

    test "json_schema format with schema works for capable OpenAI models" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

      opts = [
        stream: false,
        provider_options: [
          response_format: %{
            type: "json_schema",
            json_schema: %{
              name: "person",
              schema: [
                name: [type: :string, required: true],
                age: [type: :pos_integer, required: true]
              ]
            }
          }
        ]
      ]

      body = Azure.OpenAI.format_request("gpt-4o-2024-08-06", context, opts)

      assert body[:response_format][:type] == "json_schema"
      assert body[:response_format][:json_schema][:name] == "person"
    end
  end
end
