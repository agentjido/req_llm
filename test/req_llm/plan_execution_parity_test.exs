defmodule ReqLLM.PlanExecutionParityTest do
  @moduledoc """
  Characterizes where `ReqLLM.plan/3` agrees and disagrees with the request plan
  that execution actually builds, for #1365 and #1377.

  Execution is observed through the public generation functions with a stub HTTP
  adapter for buffered requests and an `on_finch_request` hook that halts before
  any connection for streamed requests. Tests named `finding:` pin today's
  behavior of a difference between the two so a later correction fails them on
  purpose. The sticky WebSocket fallback disagreement is tracked by draft PR #1383
  and is not repeated here.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias ReqLLM.{Context, RequestPlan}
  alias ReqLLM.Providers.{Anthropic, CatalogGateway, OpenAI}
  alias ReqLLM.Test.HTTPAdapter

  @key "plan-parity-key-2291"
  @halt "plan parity: halt before network"
  @schema [name: [type: :string, required: true]]

  @anthropic "anthropic:claude-sonnet-4-5-20250929"
  @responses "openai:gpt-4o-mini"
  @chat_wire %{provider: :openai, id: "chat-latest", extra: %{wire: %{protocol: "openai_chat"}}}
  @inferred_chat %{provider: :openai, id: "unregistered-chat-model"}
  @inferred_responses %{provider: :openai, id: "gpt-5-unregistered"}

  @inferred_chat_warning "Defaulted to OpenAI Chat Completions because model wire metadata is absent"
  @inferred_responses_warning "Inferred OpenAI Responses because model wire metadata is absent"

  setup do
    config_before = Application.get_all_env(:req_llm)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:req_llm),
          not Keyword.has_key?(config_before, key),
          do: Application.delete_env(:req_llm, key)

      for {key, value} <- config_before, do: Application.put_env(:req_llm, key, value)
    end)

    :ok
  end

  describe "supported buffered operations agree" do
    test "surface, transport, operation, warnings, method, and route" do
      cases = [
        {"explicit Responses", @responses, :chat, :openai_responses, []},
        {"explicit Responses object", @responses, :object, :openai_responses, []},
        {"explicit Chat Completions", @chat_wire, :chat, :openai_chat_completions, []},
        {"explicit Chat Completions object", @chat_wire, :object, :openai_chat_completions, []},
        {"inferred Chat Completions", @inferred_chat, :chat, :openai_chat_completions,
         [@inferred_chat_warning]},
        {"inferred Responses", @inferred_responses, :object, :openai_responses, []},
        {"Anthropic", @anthropic, :chat, :anthropic_messages, []},
        {"Anthropic object", @anthropic, :object, :anthropic_messages, []}
      ]

      for {label, model, operation, surface, warnings} <- cases do
        assert {:ok, diagnostic} = ReqLLM.plan(model, operation, api_key: @key)
        %{request: request} = run_buffered(model, operation, [])
        plan = request.private[:req_llm_request_plan]

        assert {diagnostic.surface, diagnostic.transport, diagnostic.warnings} ==
                 {surface, :req, warnings},
               label

        assert {plan.surface, plan.transport, plan.warnings} == {surface, :req, warnings}, label
        assert diagnostic.operation == plan.operation, label
        assert diagnostic.model.provider == plan.provider, label
        assert diagnostic.route.method == request.method, label
        assert String.ends_with?(URI.to_string(request.url), diagnostic.route.path), label
      end
    end

    test "an ignored stream transport selection warns identically" do
      opts = [provider_options: [openai_stream_transport: :websocket]]
      warning = "Ignored streaming transport selection for a non-streaming request plan"

      assert {:ok, %{warnings: [^warning], transport: :req}} =
               ReqLLM.plan(@responses, :chat, opts)

      plan = run_buffered(@responses, :chat, opts).request.private[:req_llm_request_plan]
      assert {plan.warnings, plan.transport} == {[warning], :req}
    end
  end

  describe "supported streamed operations agree" do
    test "surface, transport, method, and route for chat" do
      cases = [
        {"Responses", @responses, OpenAI, :openai_responses},
        {"Chat Completions", @chat_wire, OpenAI, :openai_chat_completions},
        {"inferred Chat Completions", @inferred_chat, OpenAI, :openai_chat_completions},
        {"Anthropic", @anthropic, Anthropic, :anthropic_messages}
      ]

      for {label, model, provider, surface} <- cases do
        assert {:ok, diagnostic} = ReqLLM.plan(model, :chat, stream: true)
        %{finch: finch} = run_stream(model, [])
        plan = finch.private[:req_llm_request_plan]
        {:ok, resolved} = ReqLLM.model(model)
        {:ok, runtime} = RequestPlan.from_stream(resolved, :chat, provider, stream: true)

        assert {diagnostic.surface, diagnostic.transport} == {surface, :finch}, label
        assert {plan.surface, plan.transport} == {surface, :finch}, label
        assert {runtime.surface, runtime.transport} == {surface, :finch}, label
        assert diagnostic.route.method == :post and finch.method == "POST", label
        assert String.ends_with?(finch.path, diagnostic.route.path), label
        assert diagnostic.warnings == plan.warnings, label
      end
    end

    test "surface, transport, and route for streamed objects" do
      {:ok, schema} = ReqLLM.Schema.compile(@schema)
      context = Context.new([Context.user("Hello")])

      for {model, provider, surface} <- [
            {@responses, OpenAI, :openai_responses},
            {@anthropic, Anthropic, :anthropic_messages}
          ] do
        {:ok, resolved} = ReqLLM.model(model)
        opts = [api_key: @key, stream: true, operation: :object, compiled_schema: schema]

        assert {:ok, diagnostic} = ReqLLM.plan(resolved, :object, stream: true)
        assert {:ok, runtime} = RequestPlan.from_stream(resolved, :object, provider, opts)
        assert {:ok, finch} = provider.attach_stream(resolved, context, opts, nil)
        plan = finch.private[:req_llm_request_plan]

        assert {diagnostic.operation, plan.operation, runtime.operation} ==
                 {:object, :object, :object}

        assert {diagnostic.surface, plan.surface, runtime.surface} == {surface, surface, surface}

        assert {diagnostic.transport, plan.transport, runtime.transport} ==
                 {:finch, :finch, :finch}

        assert String.ends_with?(finch.path, diagnostic.route.path)
      end
    end

    test "an explicit WebSocket request reports the WebSocket transport and route" do
      opts = [stream: true, provider_options: [openai_stream_transport: :websocket]]
      {:ok, model} = ReqLLM.model(@responses)

      assert {:ok, diagnostic} = ReqLLM.plan(model, :chat, opts)
      assert {:ok, runtime} = RequestPlan.from_stream(model, :chat, OpenAI, opts)

      assert {:ok, config} =
               OpenAI.attach_websocket_stream(model, Context.new([Context.user("Hi")]),
                 api_key: @key,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert diagnostic.route == %{method: :websocket, path: "/responses"}
      assert {diagnostic.surface, diagnostic.transport} == {:openai_responses, :websocket}
      assert {runtime.surface, runtime.transport} == {:openai_responses, :websocket}

      assert {config.request_plan.surface, config.request_plan.transport} ==
               {:openai_responses, :websocket}

      assert String.starts_with?(config.url, "wss://")
      assert String.ends_with?(config.url, diagnostic.route.path)
    end
  end

  describe "option translation and warnings agree" do
    test "OpenAI Chat buffered translation matches the executed request and its logged warnings" do
      opts = [max_tokens: 64, temperature: 0.2]
      assert {:ok, diagnostic} = ReqLLM.plan(@chat_wire, :chat, opts)

      log = capture_log(fn -> send(self(), {:run, run_buffered(@chat_wire, :chat, opts)}) end)
      assert_received {:run, %{request: request}}

      assert diagnostic.options.translated == [:max_completion_tokens]
      assert request.options[:max_completion_tokens] == 64
      refute Map.has_key?(request.options, :max_tokens)
      refute Map.has_key?(request.options, :temperature)

      assert length(diagnostic.warnings) == 2
      assert Enum.all?(diagnostic.warnings, &String.contains?(log, &1))
      assert length(String.split(log, "[warning]")) - 1 == 2
    end

    test "Anthropic streamed translation matches the executed request body" do
      opts = [max_tokens: 64, presence_penalty: 0.3, stop: "END"]
      assert {:ok, diagnostic} = ReqLLM.plan(@anthropic, :chat, [stream: true] ++ opts)
      %{finch: finch} = run_stream(@anthropic, opts)
      body = finch.body |> IO.iodata_to_binary() |> Jason.decode!()

      assert diagnostic.options.canonical == [:max_tokens, :presence_penalty, :stop, :stream]
      assert diagnostic.options.translated == [:max_tokens, :stop_sequences, :stream]

      assert Map.keys(body) |> Enum.sort() == [
               "max_tokens",
               "messages",
               "model",
               "stop_sequences",
               "stream"
             ]

      assert diagnostic.warnings == []
    end

    test "provider_options defaults from application config appear in both" do
      Application.put_env(:req_llm, :anthropic, provider_options: [anthropic_top_k: 5])

      assert {:ok, diagnostic} = ReqLLM.plan(@anthropic, :chat, [])
      %{finch: finch} = run_stream(@anthropic, [])
      body = finch.body |> IO.iodata_to_binary() |> Jason.decode!()

      assert diagnostic.options == %{
               canonical: [:anthropic_top_k],
               translated: [:anthropic_top_k]
             }

      assert body["top_k"] == 5
    end
  end

  describe "credential sanitization" do
    test "execution sends the credential and the diagnostic neither names nor echoes it" do
      credentials = [
        api_key: @key,
        access_token: @key,
        auth_mode: :oauth,
        auth_file: @key,
        oauth_file: @key,
        oauth_http_options: [headers: [{"x-oauth", @key}]],
        chatgpt_account_id: @key
      ]

      assert {:ok, diagnostic} =
               ReqLLM.plan(@anthropic, :chat, credentials ++ [base_url: "https://example.test"])

      %{request: request} = run_buffered(@anthropic, :chat, api_key: @key)
      %{finch: finch} = run_stream(@anthropic, api_key: @key)

      assert Req.Request.get_header(request, "x-api-key") == [@key]
      assert {"x-api-key", @key} in finch.headers

      serialized = inspect(diagnostic) <> Jason.encode!(diagnostic)
      refute serialized =~ @key
      refute serialized =~ "example.test"
      assert diagnostic.options.canonical == [:base_url]
      assert diagnostic.options.translated == [:base_url]
    end

    test "request payload options are omitted by name while the executed request carries them" do
      {:ok, schema} = ReqLLM.Schema.compile(@schema)
      context = Context.new([Context.user(@key)])

      assert {:ok, diagnostic} =
               ReqLLM.plan(@anthropic, :object,
                 context: context,
                 text: @key,
                 compiled_schema: schema,
                 max_tokens: 64
               )

      assert diagnostic.options.canonical == [:max_tokens]
      refute inspect(diagnostic) =~ @key

      %{request: request} = run_buffered(@anthropic, :object, max_tokens: 64)
      assert %Context{} = request.options[:context]
    end

    test "credential values are replaced inside warnings and policy errors" do
      assert {:ok, diagnostic} = ReqLLM.plan(@inferred_chat, :chat, api_key: "Chat")
      assert diagnostic.warnings == [String.replace(@inferred_chat_warning, "Chat", "[REDACTED]")]

      assert {:error, error} =
               ReqLLM.plan(@chat_wire, :chat,
                 api_key: "Renamed",
                 max_tokens: 64,
                 on_unsupported: :error
               )

      assert Exception.message(error) =~ "[REDACTED] :max_tokens to :max_completion_tokens"
      refute Exception.message(error) =~ "Renamed"
    end
  end

  describe "unsupported combinations agree on rejection" do
    test "WebSocket transport on Anthropic fails with the same message in every path" do
      opts = [stream: true, provider_options: [openai_stream_transport: :websocket]]
      message = "WebSocket transport is not supported by Anthropic Messages"

      assert {:error, diagnostic_error} = ReqLLM.plan(@anthropic, :chat, opts)
      assert {:error, buffered_error} = run_buffered(@anthropic, :chat, opts).result

      assert {:error, {:http_streaming_failed, {:provider_build_failed, stream_error}}} =
               run_stream(@anthropic, opts).result

      for error <- [diagnostic_error, buffered_error, stream_error] do
        assert %ReqLLM.Error.Invalid.Parameter{parameter: ^message} = error
      end
    end

    test "on_unsupported: :error fails with the same message" do
      opts = [max_tokens: 64, temperature: 0.2, on_unsupported: :error]

      assert {:error, %ReqLLM.Error.Validation.Error{} = diagnostic_error} =
               ReqLLM.plan(@chat_wire, :chat, opts)

      assert {:error, %ReqLLM.Error.Validation.Error{} = execution_error} =
               run_buffered(@chat_wire, :chat, opts).result

      assert Exception.message(diagnostic_error) == Exception.message(execution_error)
      assert Exception.message(diagnostic_error) =~ ":max_tokens"
    end

    test "an invalid wire protocol is rejected and only execution echoes it" do
      model = %{
        provider: :openai,
        id: "bad-wire",
        extra: %{wire: %{protocol: "invalid-wire-value"}}
      }

      assert {:error, diagnostic_error} = ReqLLM.plan(model, :chat)
      assert {:error, execution_error} = run_buffered(model, :chat, []).result

      assert Exception.message(diagnostic_error) =~ "wire protocol is invalid"
      refute Exception.message(diagnostic_error) =~ "invalid-wire-value"
      assert Exception.message(execution_error) =~ "invalid-wire-value"
    end
  end

  describe "#1364 catalog-only and disabled operations agree on rejection" do
    test "a catalog-only model is rejected before any request" do
      model = LLMDB.Model.new!(%{provider: :openai, id: "catalog-only-model", catalog_only: true})

      for operation <- [:chat, :object] do
        assert {:error, %{parameter: "the model is catalog-only"}} = ReqLLM.plan(model, operation)
        result = run_buffered(model, operation, [])
        assert {:error, %{parameter: "the model is catalog-only"}} = result.result
        assert result.request == nil
      end

      assert {:error,
              {:http_streaming_failed,
               {:provider_build_failed, %{parameter: "the model is catalog-only"}}}} =
               run_stream(model, []).result
    end

    test "a disabled operation is rejected while the other operation is planned and executed" do
      for {disabled, allowed, key} <- [{:chat, :object, :text}, {:object, :chat, :object}] do
        model =
          LLMDB.Model.new!(%{
            provider: :openai,
            id: "disabled-#{disabled}",
            extra: %{wire: %{protocol: "openai_responses"}},
            execution: %{key => %{supported: false}}
          })

        message = "the model does not support #{inspect(disabled)}"

        assert {:error, %{parameter: ^message}} = ReqLLM.plan(model, disabled)
        disabled_run = run_buffered(model, disabled, [])
        assert {:error, %{parameter: ^message}} = disabled_run.result
        assert disabled_run.request == nil

        assert {:ok, %{surface: :openai_responses}} = ReqLLM.plan(model, allowed)
        allowed_plan = run_buffered(model, allowed, []).request.private[:req_llm_request_plan]
        assert {allowed_plan.surface, allowed_plan.operation} == {:openai_responses, allowed}
      end
    end

    test "a gateway-only catalog-only or disabled model is rejected by both with different messages" do
      catalog_only = gateway_model(%{catalog_only: true})
      disabled = gateway_model(%{execution: %{text: %{supported: false}}})

      assert {:error, %{parameter: "the model is catalog-only"}} =
               ReqLLM.plan(catalog_only, :chat)

      assert {:error, %{parameter: "the model does not support :chat"}} =
               ReqLLM.plan(disabled, :chat)

      assert {:error, %{parameter: catalog_only_message}} =
               run_buffered(catalog_only, :chat, []).result

      assert {:error, %{parameter: disabled_message}} = run_buffered(disabled, :chat, []).result

      assert catalog_only_message =~ "cannot run chat through the catalog gateway"
      assert catalog_only_message =~ "catalog only"
      assert disabled_message =~ "cannot run chat through the catalog gateway"
    end
  end

  describe "findings: where the diagnostic and execution disagree today" do
    test "finding: the diagnostic has no catalog gateway fallback for unregistered providers" do
      model = gateway_model()
      assert :perplexity not in ReqLLM.Providers.list()
      assert {:ok, CatalogGateway} = ReqLLM.ProviderDispatch.get(model, :chat)

      for operation <- [:chat, :object] do
        assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :perplexity}} =
                 ReqLLM.plan(model, operation)
      end

      %{request: request, result: result} = run_buffered(model, :chat, [])
      assert {:error, %ReqLLM.Error.API.Request{status: 500}} = result

      assert {request.method, URI.to_string(request.url)} ==
               {:post, "https://custom.example.test/v1/custom/chat/completions"}

      assert request.private[:req_llm_request_plan] == nil

      %{finch: finch} = run_stream(model, [])

      assert {finch.method, finch.host, finch.path} ==
               {"POST", "custom.example.test", "/v1/custom/chat/completions"}

      assert finch.private == %{}

      {:ok, buffered} = RequestPlan.from_resolved(model, :chat, CatalogGateway, [], :req)
      {:ok, streamed} = RequestPlan.from_stream(model, :chat, CatalogGateway, stream: true)
      assert {buffered.surface, buffered.transport} == {:provider, :req}
      assert {streamed.surface, streamed.transport} == {:provider, :finch}
    end

    test "finding: the diagnostic accepts option names that execution rejects" do
      for {model, provider_options} <- [
            {@responses, [bogus_option: 1]},
            {@anthropic, [bogus_option: 1]}
          ] do
        assert {:ok, %{options: %{canonical: [:bogus_option], translated: [:bogus_option]}}} =
                 ReqLLM.plan(model, :chat, provider_options: provider_options)

        assert {:error, error} =
                 run_buffered(model, :chat, provider_options: provider_options).result

        assert Exception.message(error) =~ "unknown options [:bogus_option]"
      end

      assert {:ok, %{options: %{canonical: [:bogus_top]}}} =
               ReqLLM.plan(@responses, :chat, bogus_top: 1)

      assert {:error, error} = run_buffered(@responses, :chat, bogus_top: 1).result
      assert Exception.message(error) =~ "unknown options [:bogus_top]"
    end

    test "finding: a buffered request with stream: true is planned as :finch but executes through Req" do
      assert {:ok, diagnostic} = ReqLLM.plan(@responses, :chat, stream: true)
      {:ok, model} = ReqLLM.model(@responses)
      {:ok, runtime} = RequestPlan.from_resolved(model, :chat, OpenAI, [stream: true], :req)

      %{request: request} = run_buffered(@responses, :chat, stream: true)

      assert diagnostic.transport == :finch
      assert request.private[:req_llm_request_plan].transport == :finch
      assert runtime.transport == :req
      assert %Req.Request{method: :post} = request
    end

    test "finding: tuple default warnings reach the diagnostic but not the executed plan" do
      tuple = {:openai, "gpt-4o-mini", [temperature: 0.1, stream: true, bogus: 1]}

      assert {:ok, diagnostic} = ReqLLM.plan(tuple, :chat)
      [warning] = diagnostic.warnings
      assert warning =~ "Ignoring tuple model defaults for chat"
      assert diagnostic.options.canonical == [:temperature]

      stderr = capture_io(:stderr, fn -> send(self(), {:run, run_buffered(tuple, :chat, [])}) end)
      assert_received {:run, %{request: request}}

      assert stderr =~ "Ignoring tuple model defaults for chat"
      assert request.private[:req_llm_request_plan].warnings == []
    end

    test "finding: warning redaction replaces every occurrence of a short option value" do
      assert {:ok, diagnostic} = ReqLLM.plan(@inferred_chat, :chat, system_prompt: "a")
      %{request: request} = run_buffered(@inferred_chat, :chat, system_prompt: "a")

      assert request.private[:req_llm_request_plan].warnings == [@inferred_chat_warning]
      assert diagnostic.warnings == [String.replace(@inferred_chat_warning, "a", "[REDACTED]")]
    end

    test "finding: the route is a template relative to the base URL, not the executed path" do
      assert {:ok, diagnostic} = ReqLLM.plan(@responses, :chat, stream: true)
      %{finch: finch} = run_stream(@responses, [])
      assert {diagnostic.route.path, finch.path} == {"/responses", "/v1/responses"}

      opts = [base_url: "https://proxy.example.test/api"]
      assert {:ok, proxied} = ReqLLM.plan(@responses, :chat, opts)
      %{request: request} = run_buffered(@responses, :chat, opts)

      assert proxied.route == %{method: :post, path: "/responses"}
      assert URI.to_string(request.url) == "https://proxy.example.test/api/responses"
      assert proxied.options.canonical == [:base_url]
    end

    test "finding: planning and streaming reject what the runtime plan builders accept" do
      {:ok, catalog_only} = ReqLLM.model(%{provider: :openai, id: "co", catalog_only: true})

      {:ok, bad_wire} =
        ReqLLM.model(%{provider: :openai, id: "bw", extra: %{wire: %{protocol: "invalid-wire"}}})

      {:ok, chat} = ReqLLM.model(@chat_wire)
      websocket = [provider_options: [openai_stream_transport: :websocket]]

      assert {:error, _} = ReqLLM.plan(catalog_only, :chat)

      assert {:ok, %{transport: :req}} =
               RequestPlan.from_resolved(catalog_only, :chat, OpenAI, [], :req)

      assert {:ok, %{transport: :finch}} =
               RequestPlan.from_stream(catalog_only, :chat, OpenAI, [])

      assert {:error, _} = ReqLLM.plan(bad_wire, :chat)
      assert {:ok, %{surface: :provider}} = RequestPlan.from_stream(bad_wire, :chat, OpenAI, [])

      assert {:error, _} = ReqLLM.plan(chat, :chat, [stream: true] ++ websocket)

      assert {:ok, %{surface: :openai_chat_completions, transport: :websocket}} =
               RequestPlan.from_stream(chat, :chat, OpenAI, [stream: true] ++ websocket)
    end

    test "finding: WebSocket transport on OpenAI Chat is rejected by execution with a different error" do
      {:ok, chat} = ReqLLM.model(@chat_wire)
      opts = [stream: true, provider_options: [openai_stream_transport: :websocket]]
      message = "WebSocket transport is not supported by OpenAI Chat Completions"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^message}} =
               ReqLLM.plan(chat, :chat, opts)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^message}} =
               OpenAI.attach_stream(
                 chat,
                 Context.new([Context.user("Hi")]),
                 [api_key: @key] ++ opts,
                 nil
               )

      assert {:error, {:websocket_streaming_failed, {:provider_build_failed, hook}}} =
               run_stream(chat, opts).result

      assert %ReqLLM.Error.API.Request{} = hook
      assert hook.reason =~ "OpenAI WebSocket mode is only supported for Responses models"
      refute hook.reason =~ message
    end

    test "finding: stream_text accepts a non-boolean :stream that planning rejects" do
      assert {:error, %{parameter: ":stream must be a boolean"}} =
               ReqLLM.plan(@responses, :chat, stream: "yes")

      assert %{finch: %Finch.Request{}} = run_stream(@responses, stream: "yes")

      assert {:error, %{parameter: parameter}} =
               run_buffered(@responses, :chat, stream: "yes").result

      assert parameter =~ ":stream must be a boolean, got:"
    end

    test "finding: ordinary missing wire metadata never produces the inferred Responses warning" do
      raw = LLMDB.Model.new!(%{provider: :openai, id: "gpt-5-unregistered"})

      assert {:ok, :openai_responses, OpenAI.ResponsesAPI, [@inferred_responses_warning]} =
               RequestPlan.openai_surface(raw)

      assert {:ok, %{surface: :openai_responses, warnings: []}} = ReqLLM.plan(raw, :chat)
      plan = run_buffered(raw, :chat, []).request.private[:req_llm_request_plan]
      assert {plan.surface, plan.warnings} == {:openai_responses, []}
      assert ReqLLM.model!(raw).extra.wire.protocol == "openai_responses"
    end

    test "finding: string-key wire metadata beside an empty atom-key wire reports the protocol as absent" do
      model = %{
        provider: :openai,
        id: "gpt-5-unregistered",
        extra: %{"wire" => %{"protocol" => "openai_responses"}, wire: %{}}
      }

      resolved = ReqLLM.model!(model)
      assert resolved.extra["wire"] == %{"protocol" => "openai_responses"}
      assert resolved.extra.wire == %{}

      assert {:ok, diagnostic} = ReqLLM.plan(model, :chat)
      buffered = run_buffered(model, :chat, []).request.private[:req_llm_request_plan]
      streamed = run_stream(model, []).finch.private[:req_llm_request_plan]

      assert diagnostic.surface == :openai_responses
      assert diagnostic.warnings == [@inferred_responses_warning]

      assert {buffered.surface, buffered.warnings} ==
               {:openai_responses, [@inferred_responses_warning]}

      assert {streamed.surface, streamed.warnings} ==
               {:openai_responses, [@inferred_responses_warning]}
    end

    test "finding: the diagnostic never reports fallbacks, including the gateway" do
      assert {:ok, %{fallbacks: []}} = ReqLLM.plan(@responses, :chat)
      assert {:ok, %{fallbacks: []}} = ReqLLM.plan(@inferred_chat, :chat)
      assert {:error, _} = ReqLLM.plan(gateway_model(), :chat)
    end
  end

  defp run_buffered(model, :chat, opts) do
    parent = self()

    http =
      HTTPAdapter.options(fn request ->
        send(parent, {:buffered_request, request})
        {request, Req.Response.new(status: 500, body: "plan parity stub")}
      end)

    result =
      ReqLLM.generate_text(model, "Hello", execution_opts(opts) ++ [req_http_options: http])

    %{result: result, request: take_request(:buffered_request)}
  end

  defp run_buffered(model, :object, opts) do
    parent = self()

    http =
      HTTPAdapter.options(fn request ->
        send(parent, {:buffered_request, request})
        {request, Req.Response.new(status: 500, body: "plan parity stub")}
      end)

    result =
      ReqLLM.generate_object(
        model,
        "Hello",
        @schema,
        execution_opts(opts) ++ [req_http_options: http]
      )

    %{result: result, request: take_request(:buffered_request)}
  end

  defp run_stream(model, opts) do
    result = ReqLLM.stream_text(model, "Hello", stream_opts(opts))
    %{result: result, finch: take_request(:finch_request)}
  end

  defp execution_opts(opts), do: Keyword.merge([api_key: @key, max_retries: 0], opts)

  defp stream_opts(opts) do
    parent = self()

    halt = fn finch_request ->
      send(parent, {:finch_request, finch_request})
      raise @halt
    end

    Keyword.merge([api_key: @key, max_retries: 0], opts) ++ [on_finch_request: halt]
  end

  defp take_request(tag) do
    receive do
      {^tag, request} -> request
    after
      0 -> nil
    end
  end

  defp gateway_model(overrides \\ %{}) do
    %{
      provider: :perplexity,
      id: "catalog-model",
      capabilities: %{streaming: %{text: true}},
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          path: "/chat/completions",
          provider_model_id: "wire-model",
          base_url: "https://custom.example.test/v1/custom"
        }
      }
    }
    |> Map.merge(overrides)
    |> ReqLLM.model!()
  end
end
