defmodule ReqLLM.Providers.Azure.RoutingTest do
  @moduledoc """
  Tests for Azure provider routing and deployment.

  Covers:
  - Multi-family routing (OpenAI vs Anthropic endpoints)
  - Model family validation
  - Cross-family model switching
  - Deployment name variations
  - Deployment name edge cases
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1, request_header: 2]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Azure

  describe "multi-family routing" do
    test "routes GPT models to chat/completions endpoint" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-deployment"
        )

      assert request.url =~ "/chat/completions"
      refute request.url =~ "/messages"
    end

    test "routes o1 models to chat/completions endpoint" do
      model = traditional_reasoning_model()
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          context,
          api_key: "test-api-key",
          deployment: "my-deployment",
          base_url: "https://my-resource.openai.azure.com/openai",
          stream: true
        )

      url_string = Request.build_url(request)
      assert url_string =~ "/chat/completions"
      refute url_string =~ "/messages"
    end

    test "routes gpt-5.4 models to responses endpoint" do
      model = ReqLLM.Test.AzureModelHelpers.responses_model("gpt-5.4")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-deployment"
        )

      assert request.url =~ "/responses"
      refute request.url =~ "/chat/completions"

      body = decoded_request_body(request)
      assert body["model"] == "gpt-5.4"
      assert is_list(body["input"])
      refute Map.has_key?(body, "messages")
    end

    test "routes gpt-5.4 streaming requests to responses endpoint" do
      model = ReqLLM.Test.AzureModelHelpers.responses_model("gpt-5.4")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          context,
          api_key: "test-api-key",
          deployment: "my-deployment",
          base_url: "https://my-resource.openai.azure.com/openai",
          stream: true
        )

      url_string = Request.build_url(request)
      assert url_string =~ "/responses"
      refute url_string =~ "/chat/completions"

      body = decoded_request_body(request)
      assert body["model"] == "gpt-5.4"
      assert is_list(body["input"])
      refute Map.has_key?(body, "messages")
    end

    test "uses correct headers for GPT models" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          context,
          api_key: "test-api-key",
          deployment: "my-deployment",
          base_url: "https://my-resource.openai.azure.com/openai",
          stream: true
        )

      assert request_header(request, "api-key") == "test-api-key"
      assert request_header(request, "anthropic-version") == nil
    end

    test "routes Claude models to messages endpoint" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "claude-deployment"
        )

      assert request.url =~ "/messages"
      refute request.url =~ "/chat/completions"
    end

    test "routes Claude models to messages endpoint in streaming" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          context,
          api_key: "test-api-key",
          deployment: "claude-deployment",
          base_url: "https://my-resource.openai.azure.com/openai",
          stream: true
        )

      url_string = Request.build_url(request)
      assert url_string =~ "/messages"
      refute url_string =~ "/chat/completions"
    end

    test "uses correct headers for Claude models" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          context,
          api_key: "test-api-key",
          deployment: "claude-deployment",
          base_url: "https://my-resource.openai.azure.com/openai",
          stream: true
        )

      assert request_header(request, "x-api-key") == "test-api-key"
      assert request_header(request, "anthropic-version") == "2023-06-01"
    end
  end

  describe "model family validation" do
    test "raises error for unknown model family" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("unknown-model-xyz")

      assert_raise ArgumentError, ~r/Unknown Azure model family.*unknown-model-xyz/, fn ->
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )
      end
    end

    test "recognizes gpt family" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/chat/completions"
    end

    test "recognizes text-embedding family" do
      model = ReqLLM.Test.AzureModelHelpers.embedding_model("text-embedding-3-small")

      {:ok, request} =
        Azure.prepare_request(
          :embedding,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/embeddings"
    end

    test "provider_model_id takes precedence over id for model family routing" do
      model = %LLMDB.Model{
        id: "my-custom-alias",
        provider: :azure,
        provider_model_id: "gpt-4o",
        capabilities: %{chat: true},
        extra: %{}
      }

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/chat/completions"
    end
  end

  describe "cross-family model switching" do
    test "routes OpenAI models to chat/completions endpoint" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "gpt-deployment"
        )

      assert request.url =~ "/chat/completions"
      refute request.url =~ "/messages"
    end

    test "applies correct formatter for OpenAI models (no model field, string keys)" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])
      body = Azure.OpenAI.format_request("gpt-4o", context, stream: false)

      refute Map.has_key?(body, "model")
      assert Map.has_key?(body, :messages)
      assert is_list(body[:messages])
      assert hd(body[:messages])[:role] == "user"
    end

    test "applies correct formatter for Claude models (model field, atom keys)" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])
      body = Azure.Anthropic.format_request("claude-3-5-sonnet-20241022", context, stream: false)

      assert body.model == "claude-3-5-sonnet-20241022"
      assert Map.has_key?(body, :messages)
      assert is_list(body.messages)
      assert hd(body.messages).role == "user"
    end

    test "uses correct api-key header for each model family" do
      openai_model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")
      claude_model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      {:ok, openai_request} =
        Azure.prepare_request(
          :chat,
          openai_model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "gpt-deployment",
          api_key: "test-key"
        )

      {:ok, claude_request} =
        Azure.prepare_request(
          :chat,
          claude_model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "claude-deployment",
          api_key: "test-key"
        )

      assert request_header(openai_request, "api-key") == "test-key"
      assert request_header(claude_request, "x-api-key") == "test-key"
    end

    test "includes anthropic-version header only for Claude models" do
      openai_model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")
      claude_model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      {:ok, openai_request} =
        Azure.prepare_request(
          :chat,
          openai_model,
          "Hello",
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "gpt-deployment"
        )

      {:ok, claude_request} =
        Azure.prepare_request(
          :chat,
          claude_model,
          "Hello",
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "claude-deployment"
        )

      assert request_header(openai_request, "anthropic-version") == nil
      assert request_header(claude_request, "anthropic-version") == "2023-06-01"
    end
  end

  describe "deployment name variations" do
    test "uses explicit deployment option over model ID" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-custom-deployment"
        )

      assert request.url =~ "/deployments/my-custom-deployment/"
      refute request.url =~ "/deployments/gpt-4o/"
    end

    test "handles deployment names with special characters" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "gpt-4o-prod-v2"
        )

      assert request.url =~ "/deployments/gpt-4o-prod-v2/"
    end

    test "falls back to model ID when deployment not specified" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("gpt-4o")

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/deployments/gpt-4o/"
    end

    test "does not auto-use provider_model_id for deployment (requires explicit option)" do
      model = %LLMDB.Model{
        id: "gpt-4o",
        provider: :azure,
        capabilities: %{chat: true},
        provider_model_id: "gpt-4o-2024-08-06"
      }

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/deployments/gpt-4o/"
      refute request.url =~ "/deployments/gpt-4o-2024-08-06/"
    end

    test "provider_model_id IS used for model family routing" do
      model = %LLMDB.Model{
        id: "my-claude-alias",
        provider: :azure,
        capabilities: %{chat: true},
        provider_model_id: "claude-3-5-sonnet-20241022"
      }

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          api_key: "test-key",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "claude-deployment"
        )

      assert request.url =~ "/messages"
      refute request.url =~ "/chat/completions"
    end

    test "deployment precedence: explicit option > model.id" do
      model = %LLMDB.Model{
        id: "gpt-4o",
        provider: :azure,
        capabilities: %{chat: true},
        provider_model_id: "gpt-4o-2024-08-06"
      }

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "production-gpt4"
        )

      assert request.url =~ "/deployments/production-gpt4/"
      refute request.url =~ "/deployments/gpt-4o/"
      refute request.url =~ "/deployments/gpt-4o-2024-08-06/"
    end
  end

  describe "deployment name edge cases" do
    test "accepts deployment with hyphens" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my-gpt-4o-deployment"
        )

      assert request.url =~ "/deployments/my-gpt-4o-deployment/"
    end

    test "accepts deployment with underscores" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "my_gpt_4o_deployment"
        )

      assert request.url =~ "/deployments/my_gpt_4o_deployment/"
    end

    test "accepts deployment with numbers" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai",
          deployment: "gpt4o-v2-20240101"
        )

      assert request.url =~ "/deployments/gpt4o-v2-20240101/"
    end

    test "uses model.id as default deployment" do
      model = traditional_openai_model()

      {:ok, request} =
        Azure.prepare_request(
          :chat,
          model,
          "Hello",
          base_url: "https://my-resource.openai.azure.com/openai"
        )

      assert request.url =~ "/deployments/gpt-4o/"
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

  defp traditional_reasoning_model do
    %LLMDB.Model{
      id: "o1-mini",
      provider: :azure,
      capabilities: %{chat: true},
      extra: %{}
    }
  end
end
