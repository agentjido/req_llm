defmodule ReqLLM.Providers.Azure.ErrorHandlingTest do
  @moduledoc """
  Tests for Azure provider error handling.

  Covers:
  - decode_response error extraction and formatting
  - Azure-specific error scenarios (validation, unsupported operations)
  - HTTP error status code handling
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Azure

  describe "decode_response error handling" do
    test "extracts error message from standard Azure error format" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url])
        |> Req.Request.merge_options(context: context)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      error_body = %{
        "error" => %{
          "message" => "The API key is invalid",
          "type" => "authentication_error",
          "code" => "invalid_api_key"
        }
      }

      response = %Req.Response{status: 401, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 401
      assert result.reason =~ "authentication_error"
      assert result.reason =~ "invalid_api_key"
    end

    test "extracts error message from simple error format" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url])
        |> Req.Request.merge_options(context: context)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      error_body = %{"error" => %{"message" => "Rate limit exceeded"}}

      response = %Req.Response{status: 429, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 429
      assert result.reason =~ "Rate limit exceeded"
    end

    test "handles string error body" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url])
        |> Req.Request.merge_options(context: context)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      error_body = "Service unavailable"

      response = %Req.Response{status: 503, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 503
      assert result.reason == "Service unavailable"
    end

    test "handles successful response with missing expected fields gracefully" do
      model = traditional_openai_model()
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url, :operation, :model])
        |> Req.Request.merge_options(
          context: context,
          operation: :chat,
          model: model.id
        )
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )
        |> Req.Request.put_private(:model, model)

      malformed_body = %{"unexpected" => "response"}

      response = %Req.Response{status: 200, body: malformed_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %Req.Response{body: %ReqLLM.Response{}} = result
      assert result.body.finish_reason == nil
    end

    test "extracts error from nested Azure error structure" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(
          method: :post,
          url: "https://test.openai.azure.com/openai/deployments/test/chat/completions"
        )
        |> Req.Request.put_private(:context, context)
        |> Req.Request.put_private(:model, model)

      error_body = %{
        "error" => %{
          "code" => "DeploymentNotFound",
          "message" => "The API deployment for this resource does not exist.",
          "innererror" => %{
            "code" => "ModelNotFound",
            "message" => "Model 'gpt-4o-invalid' not found in deployment"
          }
        }
      }

      response = %Req.Response{status: 404, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 404
      assert result.reason =~ "DeploymentNotFound"
    end

    test "handles quota exceeded error" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(
          method: :post,
          url: "https://test.openai.azure.com/openai/deployments/test/chat/completions"
        )
        |> Req.Request.put_private(:context, context)
        |> Req.Request.put_private(:model, model)

      error_body = %{
        "error" => %{
          "code" => "429",
          "message" =>
            "Requests to the ChatCompletions_Create Operation under Azure OpenAI API version 2024-08-01-preview have exceeded token rate limit of your current OpenAI S0 pricing tier."
        }
      }

      response = %Req.Response{status: 429, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 429
      assert result.reason =~ "rate limit" or result.reason =~ "429"
    end

    test "handles content filter error" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(
          method: :post,
          url: "https://test.openai.azure.com/openai/deployments/test/chat/completions"
        )
        |> Req.Request.put_private(:context, context)
        |> Req.Request.put_private(:model, model)

      error_body = %{
        "error" => %{
          "code" => "content_filter",
          "message" =>
            "The response was filtered due to the prompt triggering Azure OpenAI's content management policy.",
          "status" => 400,
          "innererror" => %{
            "code" => "ResponsibleAIPolicyViolation",
            "content_filter_result" => %{
              "hate" => %{"filtered" => false, "severity" => "safe"},
              "self_harm" => %{"filtered" => true, "severity" => "high"}
            }
          }
        }
      }

      response = %Req.Response{status: 400, body: error_body}

      {_req, result} = Azure.decode_response({request, response})

      assert %ReqLLM.Error.API.Response{} = result
      assert result.status == 400
      assert result.reason =~ "content_filter"
    end

    test "handles response with empty choices array" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url, :operation, :model])
        |> Req.Request.merge_options(context: context, operation: :chat, model: model.id)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )
        |> Req.Request.put_private(:model, model)

      body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "model" => "gpt-4o",
        "choices" => [],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 0, "total_tokens" => 10}
      }

      response = %Req.Response{status: 200, body: body}

      {_req, result} = Azure.decode_response({request, response})

      assert %Req.Response{body: %ReqLLM.Response{}} = result
    end

    test "handles response with null content" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url, :operation, :model])
        |> Req.Request.merge_options(context: context, operation: :chat, model: model.id)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )
        |> Req.Request.put_private(:model, model)

      body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "model" => "gpt-4o",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => nil},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 0, "total_tokens" => 10}
      }

      response = %Req.Response{status: 200, body: body}

      {_req, result} = Azure.decode_response({request, response})

      assert %Req.Response{body: %ReqLLM.Response{}} = result
    end

    test "handles response with tool_calls but missing function field" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(url: "/test", method: :post)
        |> Req.Request.register_options([:context, :api_key, :base_url, :operation, :model])
        |> Req.Request.merge_options(context: context, operation: :chat, model: model.id)
        |> Azure.attach(model,
          api_key: "test-api-key",
          context: context,
          base_url: "https://my-resource.openai.azure.com/openai"
        )
        |> Req.Request.put_private(:model, model)

      body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "model" => "gpt-4o",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "tool_calls" => [%{"id" => "call_123", "type" => "function"}]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      }

      response = %Req.Response{status: 200, body: body}

      {_req, result} = Azure.decode_response({request, response})

      assert %Req.Response{} = result
    end
  end

  describe "Azure-specific error handling" do
    test "raises ArgumentError when base_url is empty" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")

      assert_raise ArgumentError, ~r/base_url/i, fn ->
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "",
          deployment: "my-deployment"
        )
      end
    end

    test "returns error for embeddings with Claude model" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      result =
        Azure.prepare_request(
          :embedding,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "claude-deployment"
        )

      assert {:error, error} = result
      assert Exception.message(error) =~ "embedding" or Exception.message(error) =~ "Claude"
    end
  end

  describe "HTTP error status codes" do
    test "returns an API error carrying the HTTP error status" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      request =
        Req.new(
          method: :post,
          url: "https://test.openai.azure.com/openai/deployments/test/chat/completions"
        )
        |> Req.Request.put_private(:context, context)
        |> Req.Request.put_private(:model, model)

      rows = [
        {401,
         %{
           "error" => %{
             "code" => "401",
             "message" => "Access denied due to invalid subscription key or wrong API endpoint."
           }
         }},
        {403,
         %{
           "error" => %{
             "code" => "PermissionDenied",
             "message" => "Principal does not have access to API/Operation."
           }
         }},
        {408, %{"error" => %{"message" => "Request timed out"}}},
        {500, "Internal Server Error"},
        {502, "Bad Gateway"},
        {503,
         %{"error" => %{"message" => "The server is temporarily unable to handle the request."}}},
        {504, "Gateway Timeout"}
      ]

      for {status, body} <- rows do
        response = %Req.Response{status: status, body: body}

        {_req, result} = Azure.decode_response({request, response})

        assert match?(%ReqLLM.Error.API.Response{}, result),
               "status #{status}: expected an API response error, got #{inspect(result)}"

        assert result.status == status, "status #{status}: got #{inspect(result.status)}"
      end
    end
  end

  defp traditional_openai_model do
    %LLMDB.Model{
      id: "gpt-4o",
      provider: :azure,
      capabilities: %{chat: true},
      extra: %{}
    }
  end
end
