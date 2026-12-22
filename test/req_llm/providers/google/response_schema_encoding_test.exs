defmodule ReqLLM.Providers.Google.ResponseSchemaEncodingTest do
  @moduledoc """
  Gemini `responseSchema` conversion, tool configuration and embedding batch bodies.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.Providers.Google

  describe "responseSchema conversion for models without JSON Schema support" do
    test "uppercases every JSON type and orders nested object properties" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
          "score" => %{"type" => "number"},
          "active" => %{"type" => "boolean"},
          "nothing" => %{"type" => "null"},
          "kind" => %{"type" => "date"},
          "location" => %{
            "type" => "object",
            "properties" => %{"lat" => %{"type" => "number"}, "lng" => %{"type" => "number"}}
          }
        },
        "propertyOrdering" => ["tags", "score", "active", "nothing", "kind", "location"]
      }

      response_schema =
        object_body("gemini-2.0-flash", schema)["generationConfig"]["responseSchema"]

      assert response_schema["type"] == "OBJECT"
      assert response_schema["propertyOrdering"] == schema["propertyOrdering"]

      assert response_schema["properties"]["tags"] == %{
               "type" => "ARRAY",
               "items" => %{"type" => "STRING"}
             }

      assert response_schema["properties"]["score"] == %{"type" => "NUMBER"}
      assert response_schema["properties"]["active"] == %{"type" => "BOOLEAN"}
      assert response_schema["properties"]["nothing"] == %{"type" => "NULL"}
      assert response_schema["properties"]["kind"] == %{"type" => "date"}

      assert response_schema["properties"]["location"] == %{
               "type" => "OBJECT",
               "properties" => %{"lat" => %{"type" => "NUMBER"}, "lng" => %{"type" => "NUMBER"}},
               "propertyOrdering" => ["lat", "lng"]
             }
    end

    test "rejects tuple-style array items" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "pair" => %{
            "type" => "array",
            "items" => [%{"type" => "string"}, %{"type" => "integer"}]
          }
        }
      }

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          object_body("gemini-2.0-flash", schema)
        end

      assert error.parameter == "schema: tuple arrays not supported"
    end

    test "Gemini 2.5 falls back to responseSchema for a schema without a JSON type" do
      schema = %{"properties" => %{"answer" => %{"type" => "string"}, "strict" => true}}

      config = object_body("gemini-2.5-flash", schema)["generationConfig"]

      refute Map.has_key?(config, "responseJsonSchema")

      assert config["responseSchema"] == %{
               "properties" => %{"answer" => %{"type" => "STRING"}, "strict" => true},
               "propertyOrdering" => ["answer", "strict"]
             }
    end

    test "requires a compiled schema for OpenAI-format messages" do
      request = %Req.Request{
        options: [
          operation: :object,
          model: "gemini-2.0-flash",
          messages: [%{"role" => "user", "content" => "Give me JSON"}]
        ]
      }

      assert_raise ArgumentError, ~r/Missing :compiled_schema/, fn ->
        Google.encode_body(request)
      end
    end
  end

  describe "toolConfig" do
    setup do
      tool =
        ReqLLM.Tool.new!(
          name: "get_weather",
          description: "Weather lookup",
          parameter_schema: [city: [type: :string]],
          callback: fn _ -> {:ok, "sunny"} end
        )

      %{tool: tool}
    end

    test "a named function tool_choice restricts calls to that function", %{tool: tool} do
      body =
        chat_body(
          tools: [tool],
          tool_choice: %{type: "function", function: %{name: "get_weather"}}
        )

      assert body["toolConfig"] == %{
               "functionCallingConfig" => %{
                 "mode" => "ANY",
                 "allowedFunctionNames" => ["get_weather"]
               }
             }
    end

    test ":required forces a function call", %{tool: tool} do
      body = chat_body(tools: [tool], tool_choice: :required)

      assert body["toolConfig"] == %{"functionCallingConfig" => %{"mode" => "ANY"}}
    end

    test "grounding config without enable or dynamic retrieval adds no search tool",
         %{tool: tool} do
      body = chat_body(tools: [tool], google_grounding: %{enable: false})

      assert [%{"functionDeclarations" => [%{"name" => "get_weather"}]}] = body["tools"]
    end
  end

  describe "embedding bodies" do
    test "a list of texts becomes one batch request per text" do
      request = %Req.Request{
        options: [
          operation: :embedding,
          model: "gemini-embedding-001",
          text: ["first", "second"],
          dimensions: 256
        ]
      }

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body == %{
               "requests" => [
                 %{
                   "model" => "models/gemini-embedding-001",
                   "content" => %{"parts" => [%{"text" => "first"}]},
                   "outputDimensionality" => 256
                 },
                 %{
                   "model" => "models/gemini-embedding-001",
                   "content" => %{"parts" => [%{"text" => "second"}]},
                   "outputDimensionality" => 256
                 }
               ]
             }
    end
  end

  defp object_body(model_id, schema) do
    {:ok, compiled} = ReqLLM.Schema.compile(schema)

    {:ok, request} =
      Google.prepare_request(:object, "google:#{model_id}", "Return JSON",
        compiled_schema: compiled
      )

    request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end

  defp chat_body(opts) do
    {:ok, request} =
      Google.prepare_request(:chat, "google:gemini-2.5-flash", context_fixture(), opts)

    request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end
end
