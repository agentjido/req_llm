defmodule ReqLLM.GenerationPlanningTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias ReqLLM.{Generation, Response, StreamResponse}
  alias ReqLLM.HTTP.Request, as: HTTPRequest
  alias ReqLLM.Router.Request
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures

  defmodule SendingRouter do
    @behaviour ReqLLM.Router

    defstruct [:result, :test_pid]

    @impl true
    def resolve(%__MODULE__{result: result, test_pid: test_pid}, %Request{} = request) do
      send(test_pid, {:routed, request})
      result
    end
  end

  defmodule ObjectHTTP do
  end

  @direct_model %{provider: :openai, id: "gpt-4-turbo"}
  @schema [name: [type: :string, required: true]]

  defp routed_model do
    LLMDB.Model.new!(%{
      provider: :openai,
      id: "x-custom",
      provider_model_id: "wire-id",
      extra: %{wire: %{protocol: "openai_chat"}}
    })
  end

  defp router(result), do: %SendingRouter{result: result, test_pid: self()}

  defp stub_object(test_pid) do
    ReqLLM.HTTP.Test.stub(ObjectHTTP, fn req ->
      body = req.body |> IO.iodata_to_binary() |> Jason.decode!()
      send(test_pid, {:wire_request, HTTPRequest.build_uri(req).path, body})

      ReqLLM.HTTP.Test.json(%{
        "id" => "cmpl_object_123",
        "model" => "gpt-4-turbo",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "id" => "call_123",
                  "type" => "function",
                  "function" => %{
                    "name" => "structured_output",
                    "arguments" => "{\"name\":\"Ada\"}"
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 4, "total_tokens" => 14}
      })
    end)
  end

  @text_stream ~s(data: {"id":"chatcmpl-123","choices":[{"delta":{"content":"Hello"}}]}\n\n) <>
                 ~s(data: {"id":"chatcmpl-123","choices":[{"delta":{"content":" world"}}]}\n\n) <>
                 "data: [DONE]\n\n"

  @object_stream ~s(data: {"id":"chatcmpl-123","choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_123","type":"function","function":{"name":"structured_output","arguments":"{\\"name\\":\\"Ada\\"}"}}]},"finish_reason":null}]}\n\n) <>
                   ~s(data: {"id":"chatcmpl-123","choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n) <>
                   "data: [DONE]\n\n"

  defp serve_stream(body) do
    peer = Fixtures.serve({:stream, "text/event-stream", [body]})
    {peer, [base_url: peer.url, api_key: "test-key", max_retries: 0, receive_timeout: 5_000]}
  end

  defp router_error_cases do
    exception = %RuntimeError{message: "router failure"}

    [
      {router({:error, :atom_reason}), "Hello", [], {:error, :atom_reason}},
      {router({:error, {:tuple, 1}}), "Hello", [], {:error, {:tuple, 1}}},
      {router({:error, exception}), "Hello", [], {:error, exception}}
    ]
  end

  defp calls do
    [
      object: fn model, prompt, opts ->
        Generation.generate_object(model, prompt, @schema, opts)
      end,
      text_stream: fn model, prompt, opts -> Generation.stream_text(model, prompt, opts) end,
      object_stream: fn model, prompt, opts ->
        Generation.stream_object(model, prompt, @schema, opts)
      end,
      structured_text: fn model, prompt, opts ->
        Generation.generate_text(model, prompt, Keyword.put(opts, :output, output()))
      end,
      structured_stream: fn model, prompt, opts ->
        Generation.stream_text(model, prompt, Keyword.put(opts, :output, output()))
      end
    ]
  end

  defp output, do: ReqLLM.Output.object(@schema)

  describe "generate_object/4" do
    test "plans a direct model and returns the object response" do
      stub_object(self())

      assert {:ok, %Response{} = response} =
               Generation.generate_object(@direct_model, "Return a person", @schema,
                 http_options: [adapter: {ReqLLM.HTTP.Test, ObjectHTTP}]
               )

      assert response.object == %{"name" => "Ada"}
      assert response.usage.total_tokens == 14
      assert_receive {:wire_request, "/v1/chat/completions", body}
      assert body["model"] == "gpt-4-turbo"
    end

    test "plans the routed model and keeps routing data out of the request" do
      stub_object(self())
      router = router({:ok, routed_model()})

      assert {:ok, %Response{} = response} =
               Generation.generate_object(router, "Return a person", @schema,
                 api_key: "test-key",
                 system_prompt: "Be brief",
                 routing_context: %{tenant: "acme"},
                 http_options: [adapter: {ReqLLM.HTTP.Test, ObjectHTTP}]
               )

      assert response.object == %{"name" => "Ada"}
      assert_receive {:routed, %Request{routing_context: %{tenant: "acme"}}}
      assert_receive {:wire_request, "/v1/chat/completions", body}
      assert body["model"] == "wire-id"
      assert Enum.map(body["messages"], & &1["role"]) == ["system", "user"]
      refute Map.has_key?(body, "routing_context")
    end
  end

  describe "stream_text/3" do
    test "plans a direct model and returns a stream response" do
      {peer, opts} = serve_stream(@text_stream)

      assert {:ok, %StreamResponse{} = response} =
               Generation.stream_text(@direct_model, "Tell me a story", opts)

      assert is_function(response.stream)
      assert response.model.id == "gpt-4-turbo"
      assert StreamResponse.text(response) == "Hello world"
      assert_receive {:peer_request, ref, head}
      assert ref == peer.ref
      assert head =~ "POST /chat/completions"
    end

    test "plans the routed model and keeps routing data out of the request" do
      {peer, opts} = serve_stream(@text_stream)
      router = router({:ok, routed_model()})

      assert {:ok, %StreamResponse{} = response} =
               Generation.stream_text(
                 router,
                 "Tell me a story",
                 opts ++ [system_prompt: "Be brief", routing_context: %{tenant: "acme"}]
               )

      assert response.model == routed_model()
      assert StreamResponse.text(response) == "Hello world"

      assert_receive {:routed, %Request{routing_context: %{tenant: "acme"}, context: context}}
      assert Enum.map(context.messages, & &1.role) == [:system, :user]
      assert_receive {:peer_request, ref, head}
      assert ref == peer.ref
      assert head =~ "POST /chat/completions"
    end
  end

  describe "stream_object/4" do
    test "plans a direct model and returns an object stream response" do
      {peer, opts} = serve_stream(@object_stream)

      assert {:ok, %StreamResponse{} = response} =
               Generation.stream_object(@direct_model, "Return a person", @schema, opts)

      assert is_function(response.stream)
      assert response.model.id == "gpt-4-turbo"
      assert {:ok, %Response{} = materialized} = StreamResponse.to_response(response)
      assert materialized.object == %{"name" => "Ada"}
      assert_receive {:peer_request, ref, head}
      assert ref == peer.ref
      assert head =~ "POST /chat/completions"
    end

    test "plans the routed model and keeps routing data out of the request" do
      {peer, opts} = serve_stream(@object_stream)
      router = router({:ok, routed_model()})

      assert {:ok, %StreamResponse{} = response} =
               Generation.stream_object(
                 router,
                 "Return a person",
                 @schema,
                 opts ++ [system_prompt: "Be brief", routing_context: %{tenant: "acme"}]
               )

      assert response.model == routed_model()
      assert {:ok, %Response{} = materialized} = StreamResponse.to_response(response)
      assert materialized.object == %{"name" => "Ada"}

      assert_receive {:routed, %Request{routing_context: %{tenant: "acme"}, context: context}}
      assert Enum.map(context.messages, & &1.role) == [:system, :user]
      assert_receive {:peer_request, ref, head}
      assert ref == peer.ref
      assert head =~ "POST /chat/completions"
    end
  end

  describe "Router errors" do
    test "pass through unchanged for every migrated call site" do
      for {name, call} <- calls(), {router, prompt, opts, expected} <- router_error_cases() do
        assert call.(router, prompt, opts) == expected, "#{name} returned a different error"
        assert_receive {:routed, _request}
      end
    end

    test "an invalid Router result returns a validation error" do
      for {name, call} <- calls(),
          result <- [:nope, {:ok, "openai:gpt-4o-mini"}, {:ok, %{provider: :openai}}] do
        assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_router_result}} =
                 call.(router(result), "Hello", []),
               "#{name} returned a different error"
      end
    end

    test "a non-map routing context returns a validation error before routing" do
      for {name, call} <- calls() do
        assert {:error,
                %ReqLLM.Error.Validation.Error{
                  tag: :invalid_routing_context,
                  context: [value: [:not, :a, :map]]
                }} = call.(router({:error, :unused}), "Hello", routing_context: [:not, :a, :map]),
               "#{name} returned a different error"
      end

      refute_received {:routed, _request}
    end

    test "an invalid prompt returns its error before routing" do
      for {name, call} <- calls() do
        assert call.(router({:error, :unused}), 42, []) == {:error, :invalid_prompt},
               "#{name} returned a different error"
      end

      refute_received {:routed, _request}
    end
  end

  describe "direct model errors" do
    test "model resolution errors pass through unchanged" do
      for {name, call} <- calls() do
        assert call.("invalid:model", "Hello", []) == {:error, :unknown_provider},
               "#{name} returned a different error"
      end
    end
  end
end
