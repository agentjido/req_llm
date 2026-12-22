defmodule ReqLLM.Providers.OpenRouterResponseDecodingTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenRouter, async: true

  alias ReqLLM.Providers.OpenRouter

  @questions %{urgent: %{type: :boolean, instructions: "Is this urgent?"}}

  defp chat_response(message) do
    %Req.Response{
      status: 200,
      body: %{
        "id" => "gen-1",
        "model" => "deepseek/deepseek-r1",
        "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "tool_calls"}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      }
    }
  end

  defp evaluation_model do
    %LLMDB.Model{
      provider: :openrouter,
      id: "evaluator",
      model: "evaluator",
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          base_url: "https://gateway.example/v1",
          path: "/v1/decisions",
          provider_model_id: "wire-evaluator"
        }
      },
      catalog_only: false
    }
  end

  defp evaluation_request do
    %Req.Request{options: %{operation: :evaluate}}
  end

  describe "DeepSeek tool calls embedded in reasoning" do
    @reasoning "I should look up the weather." <>
                 "<｜tool▁calls▁begin｜>" <>
                 ~s(<｜tool▁call▁begin｜>get_weather<｜tool▁sep｜>{"city":"Paris"}<｜tool▁call▁end｜>) <>
                 ~s(<｜tool▁call▁begin｜>get_time<｜tool▁sep｜>{"zone":"CET"}<｜tool▁call▁end｜>) <>
                 "<｜tool▁calls▁end｜>"

    test "extracts tool calls and replaces empty content with the cleaned reasoning" do
      resp = chat_response(%{"role" => "assistant", "content" => "", "reasoning" => @reasoning})

      {_req, decoded} = OpenRouter.decode_response({Req.new(), resp})
      response = decoded.body

      assert [
               %{function: %{name: "get_weather", arguments: weather_args}, id: "call_0"},
               %{function: %{name: "get_time", arguments: time_args}, id: "call_1"}
             ] = ReqLLM.Response.tool_calls(response)

      assert Jason.decode!(weather_args) == %{"city" => "Paris"}
      assert Jason.decode!(time_args) == %{"zone" => "CET"}
      assert ReqLLM.Response.text(response) == "I should look up the weather."
    end

    test "keeps existing content when the model also returned text" do
      resp =
        chat_response(%{
          "role" => "assistant",
          "content" => "Checking now.",
          "reasoning" => @reasoning
        })

      {_req, decoded} = OpenRouter.decode_response({Req.new(), resp})

      assert ReqLLM.Response.text(decoded.body) == "Checking now."
      assert length(ReqLLM.Response.tool_calls(decoded.body)) == 2
    end

    test "leaves reasoning without tool markers as plain reasoning" do
      resp =
        chat_response(%{
          "role" => "assistant",
          "content" => "Hello",
          "reasoning" => "Just greet the user."
        })

      {_req, decoded} = OpenRouter.decode_response({Req.new(), resp})

      assert ReqLLM.Response.tool_calls(decoded.body) == []
      assert ReqLLM.Response.text(decoded.body) == "Hello"
      assert ReqLLM.Response.thinking(decoded.body) == "Just greet the user."
    end

    test "decodes a JSON string body like a parsed map" do
      %Req.Response{body: body} =
        resp = chat_response(%{"role" => "assistant", "content" => "Hi"})

      {_req, decoded} =
        OpenRouter.decode_response({Req.new(), %{resp | body: Jason.encode!(body)}})

      assert ReqLLM.Response.text(decoded.body) == "Hi"
    end
  end

  describe "evaluation responses" do
    test "non-2xx responses become API errors with the parsed body" do
      resp = %Req.Response{status: 429, body: ~s({"error":{"message":"Rate limited"}})}

      {_req, error} = OpenRouter.decode_response({evaluation_request(), resp})

      assert %ReqLLM.Error.API.Response{
               reason: "OpenRouter evaluation failed",
               status: 429,
               response_body: %{"error" => %{"message" => "Rate limited"}}
             } = error
    end

    test "non-JSON error bodies are kept verbatim" do
      resp = %Req.Response{status: 502, body: "Bad gateway"}

      {_req, error} = OpenRouter.decode_response({evaluation_request(), resp})

      assert %ReqLLM.Error.API.Response{status: 502, response_body: "Bad gateway"} = error
    end
  end

  describe "prepare_request(:evaluate)" do
    test "sends provider preferences given in a provider_options map" do
      {:ok, request} =
        OpenRouter.prepare_request(
          :evaluate,
          evaluation_model(),
          %{state: "refund request", questions: @questions},
          api_key: "or-key",
          provider_options: %{"openrouter_provider" => %{"order" => ["Fireworks"]}}
        )

      assert request.options[:json].provider == %{"order" => ["Fireworks"]}
      assert request.options[:json].model == "wire-evaluator"
      assert Req.Request.get_header(request, "authorization") == ["Bearer or-key"]
    end

    test "omits provider preferences when none are given" do
      {:ok, request} =
        OpenRouter.prepare_request(
          :evaluate,
          evaluation_model(),
          %{state: "refund request", questions: @questions},
          api_key: "or-key"
        )

      refute Map.has_key?(request.options[:json], :provider)
    end

    test "rejects provider preferences that are not a map" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               OpenRouter.prepare_request(
                 :evaluate,
                 evaluation_model(),
                 %{state: "refund request", questions: @questions},
                 api_key: "or-key",
                 provider_options: [openrouter_provider: "Fireworks"]
               )

      assert message ==
               ~s(provider_options[:openrouter_provider] must be a map, got: "Fireworks")
    end
  end
end
