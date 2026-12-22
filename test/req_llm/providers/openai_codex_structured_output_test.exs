defmodule ReqLLM.Providers.OpenAICodex.StructuredOutputTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAICodex

  @model_spec "openai_codex:gpt-5.3-codex-spark"

  setup do
    {:ok, model} = ReqLLM.model(@model_spec)
    {:ok, compiled_schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])
    {:ok, model: model, compiled_schema: compiled_schema}
  end

  describe "prepare_request(:object, ...) in json_schema mode" do
    test "sends a strict json_schema text format and disables parallel tool calls", %{
      model: model
    } do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "nickname" => %{"type" => "string"}
        },
        "required" => ["name"]
      }

      body =
        object_body(model, %{schema: schema, name: "person"},
          openai_structured_output_mode: :json_schema
        )

      format = body["text"]["format"]
      assert format["type"] == "json_schema"
      assert format["name"] == "person"
      assert format["strict"] == true
      assert format["schema"]["additionalProperties"] == false
      assert Enum.sort(format["schema"]["required"]) == ["name", "nickname"]
      assert body["parallel_tool_calls"] == false
      refute Map.has_key?(body, "tools")
    end

    test "defaults the schema name and leaves the schema alone when strict is disabled", %{
      model: model
    } do
      schema = %{
        "type" => "object",
        "properties" => %{"metadata" => %{"type" => "object", "additionalProperties" => %{}}},
        "required" => []
      }

      body =
        object_body(model, %{schema: schema},
          openai_structured_output_mode: :json_schema,
          openai_json_schema_strict: false
        )

      format = body["text"]["format"]
      assert format["name"] == "output_schema"
      assert format["strict"] == false
      assert format["schema"]["required"] == []
      assert format["schema"]["properties"]["metadata"]["additionalProperties"] == %{}
    end

    test "marks the request as an object operation", %{model: model, compiled_schema: schema} do
      {:ok, request} =
        OpenAICodex.prepare_request(:object, model, "Who?",
          compiled_schema: schema,
          provider_options: [
            access_token: jwt_with_account_id("acct_object"),
            openai_structured_output_mode: :json_schema
          ]
        )

      assert request.options[:operation] == :object
      assert request.url.path == "/codex/responses"
    end
  end

  describe "prepare_request(:object, ...) in tool_strict mode" do
    test "forces a strict structured_output tool ahead of caller tools", %{
      model: model,
      compiled_schema: schema
    } do
      lookup =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look something up",
          parameter_schema: [query: [type: :string, required: true]],
          callback: fn _args -> {:ok, "found"} end
        )

      body =
        object_body(model, schema, [openai_structured_output_mode: :tool_strict], tools: [lookup])

      assert Enum.map(body["tools"], & &1["name"]) == ["structured_output", "lookup"]
      [structured | _] = body["tools"]
      assert structured["strict"] == true
      assert structured["parameters"]["required"] == ["name"]
      assert body["tool_choice"] == %{"type" => "function", "name" => "structured_output"}
      assert body["parallel_tool_calls"] == false
      refute get_in(body, ["text", "format"])
    end

    test "auto mode chooses the tool strategy when the caller supplies other tools", %{
      model: model,
      compiled_schema: schema
    } do
      lookup =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look something up",
          parameter_schema: [query: [type: :string]],
          callback: fn _args -> {:ok, "found"} end
        )

      body = object_body(model, schema, [], tools: [lookup])

      assert "structured_output" in Enum.map(body["tools"], & &1["name"])
      assert body["tool_choice"]["name"] == "structured_output"
    end
  end

  defp object_body(model, compiled_schema, provider_opts, extra_opts \\ []) do
    opts =
      [
        compiled_schema: compiled_schema,
        provider_options:
          Keyword.merge([access_token: jwt_with_account_id("acct_object")], provider_opts)
      ] ++ extra_opts

    {:ok, request} = OpenAICodex.prepare_request(:object, model, "Who is this?", opts)
    request |> OpenAICodex.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end

  defp jwt_with_account_id(account_id) do
    header =
      %{"alg" => "none", "typ" => "JWT"} |> Jason.encode!() |> Base.url_encode64(padding: false)

    payload =
      %{"https://api.openai.com/auth" => %{"chatgpt_account_id" => account_id}}
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    "#{header}.#{payload}.sig"
  end
end
