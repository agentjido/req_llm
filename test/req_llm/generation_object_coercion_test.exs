defmodule ReqLLM.GenerationObjectCoercionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Generation

  @chat_model %{provider: :openai, id: "gpt-4-turbo"}

  defp generate(arguments, schema) do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"

    Req.Test.stub(name, fn conn ->
      Req.Test.json(conn, %{
        "id" => "cmpl_object",
        "model" => "gpt-4-turbo",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{
                    "name" => "structured_output",
                    "arguments" => Jason.encode!(arguments)
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      })
    end)

    Generation.generate_object(@chat_model, "Return data", schema,
      api_key: "test-key",
      req_http_options: [plug: {Req.Test, name}]
    )
  end

  describe "generate_object/4 type coercion for non-strict models" do
    test "coerces parseable strings and leaves values that cannot be coerced unchanged" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "age" => %{"type" => "integer"},
          "verified" => %{"type" => "boolean"},
          "count" => %{"type" => "integer"},
          "rating" => %{"type" => "number"},
          "flag" => %{"type" => "boolean"},
          "name" => %{"type" => "string"},
          "nickname" => %{"type" => "string"}
        }
      }

      arguments = %{
        "age" => "7",
        "verified" => "FALSE",
        "count" => "12x",
        "rating" => "high",
        "flag" => "maybe",
        "name" => 5,
        "nickname" => nil
      }

      assert {:ok, response} = generate(arguments, schema)

      assert response.object == %{
               "age" => 7,
               "verified" => false,
               "count" => "12x",
               "rating" => "high",
               "flag" => "maybe",
               "name" => 5,
               "nickname" => nil
             }
    end
  end

  describe "generate_object!/3" do
    test "returns the coerced object" do
      name = :"#{__MODULE__}.bang"

      Req.Test.stub(name, fn conn ->
        Req.Test.json(conn, %{
          "id" => "cmpl_object",
          "model" => "gpt-4-turbo",
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "tool_calls" => [
                  %{
                    "id" => "call_1",
                    "type" => "function",
                    "function" => %{"name" => "structured_output", "arguments" => ~s({"n":"3"})}
                  }
                ]
              },
              "finish_reason" => "tool_calls"
            }
          ],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      assert Generation.generate_object!(
               @chat_model,
               "Return n",
               [n: [type: :integer, required: true]],
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, name}]
             ) == %{"n" => 3}
    end
  end
end
