defmodule ReqLLM.Providers.OpenAI.ChatRequestLimitsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.OpenAI.ChatAPI.Request

  @context Context.new([Context.user("Hi")])

  describe "token limits" do
    test "sends max_tokens under the field each model accepts" do
      for {model, expected, omitted} <- [
            {"gpt-4.1-mini", :max_completion_tokens, :max_tokens},
            {"gpt-5-chat-latest", :max_tokens, :max_completion_tokens}
          ] do
        body = Request.build_body(@context, model, [max_tokens: 64], :chat)

        assert body[expected] == 64, "#{model}: expected #{expected} to be 64"
        refute Map.has_key?(body, omitted), "#{model}: expected no #{omitted}"
      end
    end
  end

  describe "provider options" do
    test "accepts provider options as a map" do
      body =
        Request.build_body(
          @context,
          "gpt-4o",
          [provider_options: %{verbosity: :low, openai_logprobs: true}],
          :chat
        )

      assert body[:verbosity] == "low"
      assert body[:logprobs] == true
    end

    test "converts a string-keyed keyword schema to JSON Schema" do
      format = %{
        "type" => "json_schema",
        "json_schema" => %{"name" => "person", "schema" => [name: [type: :string]]}
      }

      body =
        Request.build_body(
          @context,
          "gpt-4o",
          [provider_options: [response_format: format]],
          :chat
        )

      assert body[:response_format]["json_schema"]["name"] == "person"

      assert body[:response_format]["json_schema"]["schema"]["properties"] == %{
               "name" => %{"type" => "string"}
             }
    end
  end
end
