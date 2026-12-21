defmodule ReqLLM.RuntimeTest do
  use ExUnit.Case, async: true

  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  defmodule Provider do
    def prepare_request(_operation, _model, _input, error: error), do: {:error, error}

    def prepare_request(operation, model, input, opts) do
      send(opts[:owner], {:prepared, operation, model, input, opts})
      {:ok, opts[:request]}
    end
  end

  defmodule StreamProvider do
    def attach_in_process_stream(model, context, opts) do
      send(opts[:owner], {:stream_started, model, context, opts})

      {:ok,
       [
         ReqLLM.StreamChunk.text("planned stream"),
         ReqLLM.StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ]}
    end
  end

  defmodule PlannedLookalike do
    def prepare_planned_request(plan, input) do
      send(plan.options[:owner], {:planned, plan, input})
      {:error, :planned_path}
    end

    def prepare_request(operation, model, input, opts) do
      send(opts[:owner], {:prepared, operation, model, input, opts})
      {:ok, opts[:request]}
    end
  end

  defmodule DelegatingOpenAI do
    def prepare_request(operation, model, input, opts),
      do: ReqLLM.Providers.OpenAI.prepare_request(operation, model, input, opts)
  end

  defmodule DelegatingAnthropic do
    def prepare_request(operation, model, input, opts),
      do: ReqLLM.Providers.Anthropic.prepare_request(operation, model, input, opts)
  end

  describe "planned first-party preparation" do
    setup do
      {:ok, context} = ReqLLM.Context.normalize("Hello")

      models =
        for {id, protocol} <- [
              {"planned-responses", "openai_responses"},
              {"planned-chat", "openai_chat"}
            ] do
          ReqLLM.model!(%{provider: :openai, id: id, extra: %{wire: %{protocol: protocol}}})
        end

      %{context: context, models: models}
    end

    test "prepares the same request and legacy plan metadata as the v1 callback", %{
      context: context,
      models: models
    } do
      for model <- models,
          opts <- [
            [api_key: "sk-test", max_tokens: 64],
            [api_key: "sk-test", stream: true],
            [api_key: "sk-test", stream?: true],
            [api_key: "sk-test", req_http_options: [headers: [{"x-custom", "1"}]]]
          ] do
        assert {:ok, plan} =
                 RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.OpenAI, opts, :req)

        assert {:ok, planned} = Runtime.prepare(plan, context)

        assert {:ok, v1} =
                 ReqLLM.Providers.OpenAI.prepare_request(:chat, model, context, opts)

        assert comparable(planned) == comparable(v1)
        refute Enum.any?(Map.values(planned.options), &match?(%RequestPlan{}, &1))
      end
    end

    test "keeps the v1 callback when options name a different operation", %{
      context: context,
      models: [model | _]
    } do
      for operation <- [:embedding, :object, nil] do
        opts = [api_key: "sk-test", operation: operation]

        assert {:ok, plan} =
                 RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.OpenAI, opts, :req)

        assert comparable_result(Runtime.prepare(plan, context)) ==
                 comparable_result(
                   ReqLLM.Providers.OpenAI.prepare_request(:chat, model, context, opts)
                 )
      end
    end

    test "keeps the v1 callback for modules outside the allowlist", %{
      context: context,
      models: [model | _]
    } do
      request = Req.new(url: "https://runtime.example")
      opts = [owner: self(), request: request]
      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, PlannedLookalike, opts, :req)

      assert Runtime.prepare(plan, context) == {:ok, request}
      assert_receive {:prepared, :chat, ^model, ^context, ^opts}
      refute_received {:planned, _, _}

      opts = [api_key: "sk-test", max_tokens: 64]
      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, DelegatingOpenAI, opts, :req)
      assert {:ok, delegated} = Runtime.prepare(plan, context)

      assert {:ok, v1} =
               ReqLLM.Providers.OpenAI.prepare_request(:chat, model, context, opts)

      assert comparable(delegated) == comparable(v1)
    end
  end

  describe "planned Anthropic preparation" do
    setup do
      {:ok, context} = ReqLLM.Context.normalize("Hello")

      models =
        LLMDB.models(:anthropic) ++
          Enum.map(LLMDB.models(:anthropic), &ReqLLM.model!/1) ++
          [ReqLLM.model!(%{provider: :anthropic, id: "planned-claude"})]

      %{context: context, models: models}
    end

    test "prepares the same request and legacy plan metadata as the v1 callback", %{
      context: context,
      models: models
    } do
      for model <- models,
          opts <- [
            [api_key: "test-key", max_tokens: 64],
            [api_key: "test-key", stream: true],
            [api_key: "test-key", stream?: true],
            [temperature: 0.2, system_prompt: "Be brief", max_tokens: 64, api_key: "test-key"],
            [api_key: "test-key", provider_options: [thinking: %{type: "enabled"}]],
            [api_key: "test-key", req_http_options: [headers: [{"x-custom", "1"}]]]
          ] do
        assert {:ok, plan} =
                 RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.Anthropic, opts, :req)

        assert comparable_result(Runtime.prepare(plan, context), ReqLLM.Providers.Anthropic) ==
                 comparable_result(
                   ReqLLM.Providers.Anthropic.prepare_request(:chat, model, context, opts),
                   ReqLLM.Providers.Anthropic
                 )

        assert {:ok, planned} = Runtime.prepare(plan, context)
        refute Enum.any?(Map.values(planned.options), &match?(%RequestPlan{}, &1))
      end
    end

    test "keeps the v1 callback when options name a different operation", %{
      context: context,
      models: [model | _]
    } do
      for operation <- [:embedding, :object, nil] do
        opts = [api_key: "test-key", operation: operation]

        assert {:ok, plan} =
                 RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.Anthropic, opts, :req)

        assert comparable_result(Runtime.prepare(plan, context), ReqLLM.Providers.Anthropic) ==
                 comparable_result(
                   ReqLLM.Providers.Anthropic.prepare_request(:chat, model, context, opts),
                   ReqLLM.Providers.Anthropic
                 )
      end
    end

    test "keeps the v1 callback for a delegating wrapper", %{
      context: context,
      models: [model | _]
    } do
      opts = [api_key: "test-key", max_tokens: 64]

      assert {:ok, plan} =
               RequestPlan.from_resolved(model, :chat, DelegatingAnthropic, opts, :req)

      assert {:ok, delegated} = Runtime.prepare(plan, context)

      assert {:ok, v1} =
               ReqLLM.Providers.Anthropic.prepare_request(:chat, model, context, opts)

      assert comparable(delegated, ReqLLM.Providers.Anthropic) ==
               comparable(v1, ReqLLM.Providers.Anthropic)
    end
  end

  defp comparable(%Req.Request{} = request, provider \\ ReqLLM.Providers.OpenAI) do
    private =
      request.private
      |> Map.delete(:req_llm_request_id)
      |> Map.update!(:req_llm_telemetry, &Map.delete(&1, :request_id))

    {request.url, request.method, request.headers, request.options, private,
     Keyword.keys(request.request_steps), Keyword.keys(request.response_steps),
     provider.encode_body(request).body}
  end

  defp comparable_result(result, provider \\ ReqLLM.Providers.OpenAI)

  defp comparable_result({:ok, %Req.Request{} = request}, provider),
    do: {:ok, comparable(request, provider)}

  defp comparable_result({:error, %{stacktrace: _} = error}, _provider),
    do: {:error, %{error | stacktrace: nil}}

  defp comparable_result(result, _provider), do: result

  test "executes the provider's Req pipeline before applying the operation result policy" do
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    input = <<0, 1, 255>>
    schema = NimbleOptions.new!(value: [type: :string])

    request =
      Req.new(
        url: "https://runtime.example",
        plug: fn conn ->
          assert Plug.Conn.get_req_header(conn, "x-provider") == ["prepared"]
          Plug.Conn.send_resp(conn, 202, "wire response")
        end
      )
      |> Req.Request.append_request_steps(
        provider_encode: &Req.Request.put_header(&1, "x-provider", "prepared")
      )
      |> Req.Request.append_response_steps(
        provider_decode: fn {request, response} ->
          {request, %{response | body: {:decoded, response.body}}}
        end
      )

    opts = [owner: self(), request: request, schema: schema, duplicate: 1, duplicate: 2]
    assert {:ok, plan} = RequestPlan.from_resolved(model, :ocr, Provider, opts, :req)
    result_ref = make_ref()

    policy = fn %Req.Response{status: 202, body: {:decoded, "wire response"}} ->
      {:ok, result_ref}
    end

    assert Runtime.execute(plan, input, :infinity, policy) == {:ok, result_ref}
    assert_receive {:prepared, :ocr, ^model, ^input, ^opts}
    refute_received {:prepared, _, _, _, _}
  end

  test "prepares once without sending and allows changes before repeated sends" do
    owner = self()
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    schema = NimbleOptions.new!(value: [type: :string])

    request =
      Req.new(
        url: "https://runtime.example",
        adapter: fn request ->
          send(owner, {:sent, Req.Request.get_header(request, "x-operation")})
          {request, Req.Response.new(status: 202, body: :provider_result)}
        end
      )

    opts = [owner: owner, request: request, schema: schema, duplicate: 1, duplicate: 2]
    assert {:ok, plan} = RequestPlan.from_resolved(model, :video, Provider, opts, :req)
    assert {:ok, ^request} = Runtime.prepare(plan, :input)
    assert_receive {:prepared, :video, ^model, :input, ^opts}
    refute_received {:sent, _}

    request = Req.Request.put_header(request, "x-operation", "transformed")

    for _ <- 1..2 do
      assert {:ok, :operation_result} =
               Runtime.execute_prepared(request, :infinity, fn
                 %Req.Response{status: 202, body: :provider_result} -> {:ok, :operation_result}
               end)

      assert_receive {:sent, ["transformed"]}
    end

    refute_received {:prepared, _, _, _, _}
  end

  test "executes a planned in-process stream through the runtime" do
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    {:ok, context} = ReqLLM.Context.normalize("Hello")
    opts = [owner: self(), operation: :chat]

    assert {:ok, plan} =
             RequestPlan.from_resolved(model, :chat, StreamProvider, opts, :in_process)

    assert {:ok, response} = Runtime.execute_stream(plan, context)
    assert ReqLLM.StreamResponse.text(response) == "planned stream"
    assert ReqLLM.StreamResponse.finish_reason(response) == :stop
    assert_receive {:stream_started, ^model, ^context, ^opts}
  end

  test "passes completed HTTP errors to the result policy unchanged" do
    response = Req.Response.new(status: 422, body: %{"error" => "invalid input"})

    request =
      Req.new(
        url: "https://runtime.example",
        adapter: fn request -> {request, response} end
      )

    assert {:error, {:operation_error, ^response}} =
             Runtime.execute_prepared(request, :infinity, fn response ->
               {:error, {:operation_error, response}}
             end)
  end

  test "passes preparation errors through without sending or applying the policy" do
    error = ReqLLM.Error.Invalid.Parameter.exception(parameter: "provider preparation failed")
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    assert {:ok, plan} = RequestPlan.from_resolved(model, :speech, Provider, [error: error], :req)

    assert Runtime.prepare(plan, :input) == {:error, error}

    assert Runtime.execute(plan, :input, :infinity, fn _ -> flunk("unexpected result policy") end) ==
             {:error, error}
  end

  test "passes transport errors through without applying the policy" do
    error = %Req.TransportError{reason: :closed}

    request =
      Req.new(
        url: "https://runtime.example",
        retry: false,
        adapter: fn request -> {request, error} end
      )

    assert Runtime.execute_prepared(request, :infinity, fn _ ->
             flunk("unexpected result policy")
           end) == {:error, error}
  end

  test "preserves expired deadlines without sending or applying the policy" do
    request =
      Req.new(
        url: "https://runtime.example",
        adapter: fn _ -> flunk("unexpected transport execution") end
      )

    deadline = %{timeout: 10, expires_at: System.monotonic_time(:millisecond) - 1}

    assert {:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 10}} =
             Runtime.execute_prepared(request, deadline, fn _ ->
               flunk("unexpected result policy")
             end)
  end
end
