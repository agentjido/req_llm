defmodule ReqLLM.Providers.MistralOptionsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Mistral, async: true

  alias ReqLLM.Providers.Mistral

  defp encode(options) do
    %Req.Request{options: options}
    |> Mistral.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end

  describe "translate_options prompt_mode" do
    test "normalizes :reasoning and drops unsupported modes with a warning" do
      model = ReqLLM.model!("mistral:mistral-small-latest")

      assert {[prompt_mode: "reasoning"], []} =
               Mistral.translate_options(:chat, model, prompt_mode: :reasoning)

      {opts, warnings} = Mistral.translate_options(:chat, model, prompt_mode: :fast)

      refute Keyword.has_key?(opts, :prompt_mode)

      assert warnings == [
               "Mistral supports prompt_mode value :reasoning; :fast will be ignored"
             ]
    end
  end

  describe "chat body provider options" do
    test "reads string-keyed provider_options maps" do
      body =
        encode(
          context: context_fixture(),
          model: "mistral-small-latest",
          stream: false,
          provider_options: %{"random_seed" => 9, "safe_prompt" => true}
        )

      assert body["random_seed"] == 9
      assert body["safe_prompt"] == true
    end

    test "normalizes nested response_format lists and string-keyed maps" do
      body =
        encode(
          context: context_fixture(),
          model: "mistral-small-latest",
          stream: false,
          response_format: [
            type: "json_schema",
            json_schema: [
              name: "person",
              schema: %{
                "type" => "object",
                "required" => ["name", "age"],
                properties: [name: [type: "string"], age: [type: "integer"]]
              }
            ]
          ]
        )

      assert body["response_format"] == %{
               "type" => "json_schema",
               "json_schema" => %{
                 "name" => "person",
                 "schema" => %{
                   "type" => "object",
                   "required" => ["name", "age"],
                   "properties" => %{
                     "name" => %{"type" => "string"},
                     "age" => %{"type" => "integer"}
                   }
                 }
               }
             }
    end
  end

  describe "embedding body" do
    test "output_dimension from provider_options wins over :dimensions" do
      body =
        encode(
          operation: :embedding,
          model: "mistral-embed",
          text: ["hello"],
          dimensions: 512,
          provider_options: [output_dimension: 256, output_dtype: "float"]
        )

      assert body["output_dimension"] == 256
      assert body["output_dtype"] == "float"
    end
  end
end
