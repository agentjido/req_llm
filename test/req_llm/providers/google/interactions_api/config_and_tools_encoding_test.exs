defmodule ReqLLM.Providers.Google.InteractionsAPI.ConfigAndToolsEncodingTest do
  @moduledoc """
  Interactions API generation_config, response_format and tool declaration encoding.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google

  @model_id "google:gemini-4-hydrogen"
  @api_key "test-google-key"

  describe "generation_config" do
    test "maps tool_choice modes to Interactions values" do
      for {choice, mode} <- [auto: "auto", required: "any", none: "none"] do
        assert body(tool_choice: choice)["generation_config"]["tool_choice"] == mode
      end

      assert body(tool_choice: "validated")["generation_config"]["tool_choice"] == "validated"
    end

    test "passes an explicit allowed_tools choice through" do
      choice = %{allowed_tools: %{mode: "validated", tools: ["lookup"]}}

      assert body(tool_choice: choice)["generation_config"]["tool_choice"] == %{
               "allowed_tools" => %{"mode" => "validated", "tools" => ["lookup"]}
             }
    end

    test "rejects tool_choice values it cannot express" do
      assert_raise Parameter,
                   ~r/Unsupported tool_choice mode for Interactions API: :sometimes/,
                   fn ->
                     body(tool_choice: :sometimes)
                   end

      assert_raise Parameter, ~r/Unsupported tool_choice map for Interactions API/, fn ->
        body(tool_choice: %{mode: "any"})
      end
    end

    test "a single stop string becomes a one-element stop_sequences list" do
      assert body(stop: "END")["generation_config"]["stop_sequences"] == ["END"]
    end

    test "sends a string service tier as given" do
      assert body(provider_options: [service_tier: "flex"])["service_tier"] == "flex"
    end
  end

  describe "response_format" do
    test "a list of formats is normalized entry by entry" do
      formats = [
        %{type: :json_object},
        %{type: :json_schema, json_schema: %{name: "empty"}},
        %{type: :text}
      ]

      assert body(provider_options: [response_format: formats])["response_format"] == [
               %{"type" => "text", "mime_type" => "application/json"},
               %{"type" => "text", "mime_type" => "application/json"},
               %{"type" => "text"}
             ]
    end
  end

  describe "tool declarations" do
    test "accepts OpenAI-style function maps with nested or flat definitions" do
      tools = [
        %{
          type: "function",
          function: %{
            name: "nested",
            description: "Nested",
            parameters: %{"type" => "object", "$schema" => "draft", "properties" => %{}}
          }
        },
        %{"type" => "function", "name" => "flat"}
      ]

      assert body(tools: tools)["tools"] == [
               %{
                 "type" => "function",
                 "name" => "nested",
                 "description" => "Nested",
                 "parameters" => %{"type" => "object", "properties" => %{}}
               },
               %{"type" => "function", "name" => "flat"}
             ]
    end

    test "rejects tool maps without a usable name or type" do
      assert_raise Parameter, ~r/requires a non-empty "name"/, fn ->
        body(tools: [%{type: "function", function: %{name: nil}}])
      end

      assert_raise Parameter, ~r/Unsupported tool declaration for Interactions API/, fn ->
        body(tools: [%{type: "retrieval"}])
      end
    end

    test "google_grounding with search types adds one google_search tool" do
      tools =
        body(provider_options: [google_grounding: %{enable: true, search_types: [:web, :image]}])[
          "tools"
        ]

      assert tools == [%{"type" => "google_search", "search_types" => ["web", "image"]}]

      assert body(provider_options: [google_grounding: %{enable: true}])["tools"] == [
               %{"type" => "google_search"}
             ]
    end

    test "option tools skip builtins and MCP servers already declared or repeated" do
      tools = [
        %{type: "code_execution"},
        %{type: "mcp_server", name: "docs", url: "https://docs.test"}
      ]

      servers = [
        %{name: "docs", url: "https://docs-copy.test"},
        %{name: "wiki", url: "https://wiki.test"},
        %{name: "wiki", url: "https://wiki-copy.test"},
        %{url: "https://anonymous.test"}
      ]

      encoded =
        body(
          tools: tools,
          provider_options: [google_code_execution: true, google_mcp_servers: servers]
        )["tools"]

      assert encoded == [
               %{"type" => "code_execution"},
               %{"type" => "mcp_server", "name" => "docs", "url" => "https://docs.test"},
               %{"type" => "mcp_server", "name" => "wiki", "url" => "https://wiki.test"},
               %{"type" => "mcp_server", "url" => "https://anonymous.test"}
             ]
    end
  end

  describe "system instructions and agents" do
    test "system messages contribute only their text parts" do
      context =
        Context.new([
          Context.system([ContentPart.text("Rules"), ContentPart.image(<<1>>, "image/png")]),
          Context.user("Hi")
        ])

      assert body(context, [])["system_instruction"] == "Rules"
    end

    test "agent requests send a map environment with string keys" do
      encoded =
        body(
          provider_options: [
            agent: "deep-research-pro",
            environment: %{sandbox: %{network: false}}
          ]
        )

      assert encoded["agent"] == "deep-research-pro"
      assert encoded["environment"] == %{"sandbox" => %{"network" => false}}
      refute Map.has_key?(encoded, "model")
    end
  end

  defp body(opts), do: body(Context.new([Context.user("Hi")]), opts)

  defp body(context, opts) do
    {:ok, request} =
      Google.prepare_request(
        :chat,
        @model_id,
        context,
        [api_key: @api_key, google_api: :interactions] ++ opts
      )

    Google.encode_body(request).options[:json]
  end
end
