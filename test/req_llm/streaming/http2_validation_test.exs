defmodule ReqLLM.Streaming.HTTP2ValidationTest do
  use ReqLLM.StreamingCase

  alias ReqLLM.Context
  alias ReqLLM.Streaming.FinchClient

  alias ReqLLM.Test.EventStreamServer

  describe "HTTP/2 body size validation" do
    test "allows small request bodies with HTTP/2 pools", %{origin: origin} do
      configure_http2_pools!()

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      small_prompt = "Hello, this is a small prompt"
      {:ok, context} = Context.normalize(small_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:ok, task, _http_context, _canonical_json} = result
      assert :ok = EventStreamServer.await(task)
    end

    test "allows large request bodies (>64KB) with HTTP/2-only pools", %{origin: origin} do
      configure_http2_only_pools!()

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:ok, task, _http_context, _canonical_json} = result
      assert :ok = EventStreamServer.await(task)
    end

    test "blocks large request bodies (>64KB) with mixed HTTP/1 and HTTP/2 pools", %{
      origin: origin
    } do
      configure_http2_pools!()

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:error, {:provider_build_failed, {:http2_body_too_large, body_size, protocols}}} =
               result

      assert body_size > 65_535
      assert :http2 in protocols
    end

    test "blocks large request bodies with mixed protocol origin-specific Finch pool", %{
      origin: origin
    } do
      configure_pools!(%{
        :default => [protocols: [:http1], size: 1, count: 8],
        Finch.Pool.new(origin) => [
          protocols: [:http2, :http1],
          size: 1,
          count: 8
        ]
      })

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:error, {:provider_build_failed, {:http2_body_too_large, _body_size, protocols}}} =
               result

      assert protocols == [:http2, :http1]
    end

    test "blocks large request bodies with mixed protocol URL string Finch pool", %{
      origin: origin
    } do
      configure_pools!(%{
        :default => [protocols: [:http1], size: 1, count: 8],
        origin => [protocols: [:http1, :http2], size: 1, count: 8]
      })

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:error, {:provider_build_failed, {:http2_body_too_large, _body_size, protocols}}} =
               result

      assert protocols == [:http1, :http2]
    end

    test "allows large request bodies when origin-specific pool is HTTP/2-only", %{origin: origin} do
      configure_pools!(%{
        :default => [protocols: [:http2, :http1], size: 1, count: 8],
        Finch.Pool.new(origin) => [protocols: [:http2], size: 1, count: 8]
      })

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:ok, task, _http_context, _canonical_json} = result
      assert :ok = EventStreamServer.await(task)
    end

    test "allows large request bodies with HTTP/1-only pools (default)", %{origin: origin} do
      configure_http1_pools!()

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("This is a large prompt. ", 3000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:ok, task, _http_context, _canonical_json} = result
      assert :ok = EventStreamServer.await(task)
    end

    test "error is caught by streaming module and logged", %{origin: origin} do
      configure_http2_pools!()

      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      large_prompt = String.duplicate("Large content ", 5000)
      {:ok, context} = Context.normalize(large_prompt)

      result = start_mock_stream(model, context, origin)

      assert {:error, {:provider_build_failed, {:http2_body_too_large, _body_size, _protocols}}} =
               result
    end
  end

  defp start_mock_stream(model, context, origin) do
    {:ok, stream_server} = EventStreamServer.start_link()

    FinchClient.start_stream(
      ReqLLM.Providers.OpenAI,
      model,
      context,
      [base_url: origin <> "/v1", max_retries: 0],
      stream_server
    )
  end
end
