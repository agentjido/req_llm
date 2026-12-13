defmodule ReqLLM.V1FinchTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers
  alias ReqLLM.Providers.{Alibaba, OpenAI}

  alias ReqLLM.Streaming.Retry

  @moduletag contract: :public_api
  @opts [
    api_key: "offline-key",
    base_url: "https://unit.invalid/v1",
    req_http_options: [headers: [{"x-unit", "one"}]]
  ]

  test "the stream builder returns an authenticated Finch request without dispatch" do
    context = Context.new([Context.user("Hello")])
    model = %LLMDB.Model{id: "gpt-4o", provider: :openai}

    assert {:ok, %Finch.Request{} = request} =
             OpenAI.attach_stream(model, context, @opts, ReqLLM.Finch)

    assert request.host == "unit.invalid"
    assert request.path == "/v1/responses"
    assert {"x-unit", "one"} in request.headers

    assert header_values(request, "authorization") == ["Bearer offline-key"]

    assert %{
             "stream" => true,
             "model" => "gpt-4o",
             "input" => [%{"content" => [%{"type" => "input_text", "text" => "Hello"}]}]
           } = Jason.decode!(request.body)
  end

  test "chat providers retain the V1 request body, headers and path" do
    for {provider, id} <- [
          {Providers.Groq, "llama-3.3-70b-versatile"},
          {Providers.OpenRouter, "openai/gpt-4o"},
          {Providers.XAI, "grok-3"},
          {Providers.Mistral, "mistral-large-latest"},
          {Providers.Deepseek, "deepseek-chat"},
          {Providers.Ollama, "llama3.2"}
        ] do
      request = stream_request(provider, id, @opts)
      assert request.path == "/v1/chat/completions"
      auth = if provider == Providers.Ollama, do: [], else: ["Bearer offline-key"]
      assert header_values(request, "authorization") == auth

      expected = %{
        "messages" => [%{"role" => "user", "content" => "Hello"}],
        "model" => id,
        "stream" => true,
        "stream_options" => %{"include_usage" => true}
      }

      expected =
        if provider == Providers.OpenRouter, do: Map.put(expected, "n", 1), else: expected

      assert Jason.decode!(request.body) == expected
    end
  end

  test "Anthropic and Google use the provider authentication and message format" do
    id = "claude-sonnet-4-20250514"

    anthropic =
      stream_request(
        Providers.Anthropic,
        id,
        Keyword.put(@opts, :base_url, "https://unit.invalid")
      )

    assert anthropic.path == "/v1/messages"
    assert header_values(anthropic, "x-api-key") == ["offline-key"]

    assert Jason.decode!(anthropic.body) == %{
             "messages" => [%{"role" => "user", "content" => "Hello"}],
             "model" => id,
             "stream" => true,
             "max_tokens" => 1024
           }

    google = stream_request(Providers.Google, "gemini-2.5-flash", @opts)
    assert google.path == "/v1/models/gemini-2.5-flash:streamGenerateContent"
    assert header_values(google, "x-goog-api-key") == ["offline-key"]

    assert Jason.decode!(google.body) == %{
             "contents" => [%{"parts" => [%{"text" => "Hello"}], "role" => "user"}],
             "generationConfig" => %{"candidateCount" => 1}
           }
  end

  defp stream_request(provider, id, opts) do
    model = %LLMDB.Model{provider: provider.provider_id(), id: id}
    ctx = Context.new([Context.user("Hello")])

    assert {:ok, %Finch.Request{} = request} =
             provider.attach_stream(model, ctx, opts, ReqLLM.Finch)

    assert request.host == "unit.invalid"
    assert header_values(request, "x-unit") == ["one"]
    request
  end

  defp header_values(request, key) do
    for {name, value} <- request.headers, String.downcase(name) == key, do: value
  end

  test "the Alibaba shared builder accepts the provider as the first argument" do
    model = %LLMDB.Model{id: "qwen-plus", provider: :alibaba}
    context = Context.new([Context.user("Hello")])

    assert {:ok, request} =
             Alibaba.Shared.attach_stream(Alibaba, model, context, @opts, ReqLLM.Finch)

    assert request.host == "unit.invalid"
    assert %{"stream" => true} = Jason.decode!(request.body)
  end

  test "the image driver sends a streaming generation request" do
    model = %LLMDB.Model{id: "gpt-image-1.5", provider: :openai}
    context = Context.new([Context.user("A red square")])

    assert {:ok, request} =
             OpenAI.ImagesAPI.attach_stream(
               model,
               context,
               [partial_images: 2] ++ @opts,
               ReqLLM.Finch
             )

    assert request.path == "/v1/images/generations"

    assert %{"prompt" => "A red square", "partial_images" => 2, "stream" => true} =
             Jason.decode!(request.body)
  end

  test "V1 pool defaults and per-request overrides retain their precedence" do
    assert Defaults.merge_finch_options([]) == [finch: [name: ReqLLM.Application.finch_name()]]

    assert Defaults.merge_finch_options([finch: :my_pool, other: 1], pool_timeout: 25) ==
             [finch: [pool_timeout: 25, name: :my_pool], other: 1]

    assert Defaults.merge_finch_options([finch: [name: :x, pool_timeout: 1]], pool_timeout: 2) ==
             [finch: [name: :x, pool_timeout: 1]]
  end

  test "a transport failure after a chunk preserves the V1 accumulator without another attempt" do
    stream = fn _request, _pool, state, emit, options ->
      send(self(), :called)
      assert options == [receive_timeout: 700]
      {:error, %Mint.TransportError{reason: :closed}, emit.({:data, "one"}, state)}
    end

    assert {:error, %Mint.TransportError{reason: :closed}, [data: "one"]} =
             Retry.stream(
               Finch.build(:get, "https://unit.invalid"),
               :pool,
               [],
               &[&1 | &2],
               [receive_timeout: 700, max_retries: 2],
               stream
             )

    assert_received :called
    refute_received :called
  end

  test "V1 retries a 429 before exposing the final response to a caller" do
    stream = fn _, _, state, emit, _ ->
      status = if Process.get(:retried), do: 200, else: 429
      events = [{:status, status}, {:headers, [{"retry-after", "0"}]}, {:data, "body"}, :done]
      {:ok, Enum.reduce(events, state, emit)}
    end

    request = Finch.build(:get, "https://unit.invalid")

    assert {:error, %{status: 429, response_body: "body"}, [{:headers, _}, {:status, 429}]} =
             Retry.stream(request, :pool, [], &[&1 | &2], [max_retries: 0], stream)

    opts = [max_retries: 1, on_retry: &Process.put(:retried, &1)]

    assert {:ok, [:done, {:data, "body"}, {:headers, _}, {:status, 200}]} =
             Retry.stream(request, :pool, [], &[&1 | &2], opts, stream)

    assert %{attempt: 1, next_attempt: 2, delay: 0, http_status: 429} = Process.get(:retried)
  end

  test "an interrupted stream retries only before the first data chunk" do
    stream = fn _, _, state, emit, _ ->
      if Process.get(:attempt) do
        {:ok, emit.({:data, "done"}, state)}
      else
        Process.put(:attempt, true)
        {:error, %Mint.TransportError{reason: :closed}, state}
      end
    end

    assert {:ok, [data: "done"]} =
             Retry.stream(
               Finch.build(:get, "https://unit.invalid"),
               :pool,
               [],
               &[&1 | &2],
               [max_retries: 1],
               stream
             )
  end

  test "the final HTTP error contains the ordered body and no duplicate callback" do
    stream = fn _, _, state, emit, _ ->
      events = [{:status, 503}, {:data, "temporarily "}, {:data, "unavailable"}, :done]
      {:ok, Enum.reduce(events, state, emit)}
    end

    assert {:error, %{status: 503, response_body: "temporarily unavailable"}, [status: 503]} =
             Retry.stream(
               Finch.build(:get, "https://unit.invalid"),
               :pool,
               [],
               &[&1 | &2],
               [max_retries: 0],
               stream
             )
  end

  test "V1 option filtering and provider credentials work independently of the transport" do
    assert Defaults.filter_req_opts(api_key: "secret", cache_key: 1, headers: [], telemetry: %{}) ==
             [headers: []]

    model = %LLMDB.Model{id: "gpt-4o", provider: :openai}
    assert {"offline-key", names} = Defaults.fetch_api_key_and_extra_options(OpenAI, model, @opts)
    assert names == Defaults.extra_option_keys(OpenAI)
    assert :req_http_options in names
    assert Enum.all?(OpenAI.supported_provider_options(), &(&1 in names))
  end
end
