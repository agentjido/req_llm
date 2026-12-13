defmodule ReqLLM.Provider.MigrationTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Error.Invalid.Provider
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Providers
  alias ReqLLM.Streaming.FinchClient

  @moduletag contract: :provider_extension
  @model %LLMDB.Model{provider: :migrating, id: "sample"}
  @opts [api_key: "offline", base_url: "https://offline.invalid", max_retries: 0]

  defmodule Legacy do
    @behaviour ReqLLM.Provider
    def provider_id, do: :migrating
    def prepare_request(_, _, _, _), do: {:error, :unused}
    def decode_response(_, _), do: {:error, :unused}
    def attach(_, _, _), do: raise("obsolete")
  end

  defmodule Native do
    use ReqLLM.Provider, id: :migrating, default_base_url: "https://offline.invalid"

    @impl true
    def build_body(op, model, input, opts),
      do: Map.put(super(op, model, input, opts), "tenant", "custom")

    @impl true
    def attach_stream(model, ctx, opts, pool) do
      send(self(), {:attached, pool})
      if opts[:action] == :inspect, do: send(self(), {:received, opts[:http_options]})

      case opts[:action] do
        :error ->
          {:error, :declined}

        :invalid ->
          :secret

        :delegate ->
          super(model, ctx, Keyword.delete(opts, :action), pool)

        _ ->
          finch =
            Finch.build(
              :post,
              "https://offline.invalid:9443/chat?trace=a&trace=b",
              [{"x-tenant", "custom"}],
              ~s({"tenant":"custom"}),
              pool_tag: :migration
            )

          {:ok, %{finch | private: %{tag: 1}}}
      end
    end
  end

  defmodule Bare do
    @behaviour ReqLLM.Provider
    def prepare_request(_, _, _, _), do: {:ok, %{old: "private"}}
    def decode_response(_, _), do: {:error, :unused}
    def attach_stream(_, _, _, _), do: {:ok, Finch.build(:post, "https://offline.invalid/bare")}
  end

  setup do
    context = Context.new([Context.user("test")])
    previous = :persistent_term.get(:req_llm_providers)
    on_exit(fn -> :persistent_term.put(:req_llm_providers, previous) end)
    Providers.register!(Native)
    %{context: context}
  end

  test "custom stream callbacks receive keyword options for map input" do
    opts = [action: :inspect, http_options: %{retry: false}] ++ @opts

    assert {:ok, _, _, _} =
             FinchClient.prepare_stream_request(
               Native,
               @model,
               Context.new([]),
               opts,
               ReqLLM.Finch
             )

    assert_received {:received, [retry: false]}
  end

  test "shared construction keeps signing first and gives nested options precedence" do
    sign = fn req -> ReqLLM.HTTP.Request.put_private(req, :signed, true) end

    check = fn req ->
      assert req.private.signed
      req
    end

    http = [
      before_attempt: check,
      headers: [{"x-custom", "1"}],
      retry: false,
      receive_timeout: 123
    ]

    req =
      ReqLLM.Provider.HTTPRequest.build(
        headers: [{"x-base", "1"}],
        opts: [http_options: http],
        transport_opts: [receive_timeout: 456, max_retries: 2],
        default_options: %{retry: :codex},
        default_timeout: 789,
        default_pool_timeout: true,
        stream: true,
        before_attempt: [sign],
        body: "signed payload"
      )

    assert req.headers == [{"x-base", "1"}, {"accept", "text/event-stream"}, {"x-custom", "1"}]
    assert req.options == %{retry: false, max_retries: 2, receive_timeout: 123, pool_timeout: 789}

    assert {:ok, %{body: "signed payload", private: %{signed: true}}} =
             ReqLLM.HTTP.Request.run_before_attempt(req)
  end

  test "decoders prefer the current model and accept the old key" do
    req = ReqLLM.HTTP.Request.new(private: %{req_llm_model: @model})
    assert ReqLLM.HTTP.Request.model(req) == @model
    other = %{@model | id: "new"}
    assert ReqLLM.HTTP.Request.model(ReqLLM.HTTP.Request.put_private(req, :model, other)) == other
  end

  test "old overrides fail compilation with the replacement signature" do
    for {name, args, expected} <- [
          {"attach", "_, _, _", "attach/3 with prepare_request/4"},
          {"build_body", "_", "build_body/1 with build_body/4"},
          {"encode_body", "_", "encode_body/1 with build_body/4"},
          {"decode_response", "_", "decode_response/1 with decode_response/2"}
        ] do
      error =
        assert_raise CompileError, fn ->
          Code.compile_string("""
          defmodule ReqLLM.OldOverride do
            use ReqLLM.Provider, id: :legacy, default_base_url: "https://offline.invalid"
            def #{name}(#{args}), do: :unused
          end
          """)
        end

      assert error.description =~ expected
    end
  end

  test "manual and configured providers cannot silently replace a working provider" do
    assert {:error, %Provider{} = err} = Providers.register(Legacy)
    assert Exception.message(err) =~ "attach/3 with prepare_request/4"
    assert_raise Provider, fn -> Providers.register!(Legacy) end
    ReqLLM.TestSupport.ApplicationConfig.put_env(custom_providers: [Legacy])
    assert_raise Provider, fn -> Providers.initialize() end
    assert Providers.get!(:migrating) == Native
    assert {:error, missing} = ReqLLM.Provider.Contract.validate(Legacy, [])
    assert Exception.message(missing) =~ "implement decode_response/2"
  end

  test "an invalid request fails before HTTP and does not expose the value", %{context: ctx} do
    assert {:error, %Provider{} = error} =
             Adapter.prepare_request(Bare, :chat, @model, ctx, @opts)

    assert Exception.message(error) =~ "ReqLLM.HTTP.Request"
    refute Exception.message(error) =~ "private"

    assert {:ok, %{path: "/bare"}, _, _} =
             FinchClient.build_stream_request(Bare, @model, ctx, @opts, ReqLLM.Finch)
  end

  test "the native body and explicit stream overrides work independently", %{context: ctx} do
    assert {:ok, prepared} = Native.prepare_request(:chat, @model, ctx, @opts)
    assert prepared.options.json["tenant"] == "custom"

    plan = %ReqLLM.RequestPlan{
      operation: :chat,
      model: @model,
      provider: :migrating,
      surface: :provider,
      transport: :finch,
      options: @opts,
      provider_module: Native,
      api_module: Native
    }

    for source <- [Native, plan] do
      assert {:ok, prepared, http, body} =
               FinchClient.prepare_stream_request(source, @model, ctx, @opts, ReqLLM.Finch)

      assert_received {:attached, ReqLLM.Finch}
      refute_received {:attached, _}

      assert %{
               path: "/chat",
               port: 9443,
               query: "trace=a&trace=b",
               pool_tag: :migration,
               private: %{tag: 1}
             } = prepared.finch_request

      assert {"x-tenant", "custom"} in prepared.finch_request.headers
      assert http.url == "https://offline.invalid:9443/chat"
      assert body == %{"tenant" => "custom"}
    end
  end

  test "a stream override can delegate to the default builder once", %{context: ctx} do
    hook = fn message ->
      fn request ->
        send(self(), message)
        request
      end
    end

    opts =
      [
        action: :delegate,
        http_options: [
          before_attempt: hook.(:before_attempt),
          on_finch_request: hook.(:on_finch_request)
        ]
      ] ++ @opts

    assert {:ok, %{path: "/chat/completions"}, _, %{"tenant" => "custom"}} =
             FinchClient.build_stream_request(Native, @model, ctx, opts, ReqLLM.Finch)

    assert_received {:attached, ReqLLM.Finch}
    refute_received {:attached, _}
    assert_received :before_attempt
    assert_received :on_finch_request
    refute_received :before_attempt
    refute_received :on_finch_request
  end

  test "explicit transport options override provider defaults without replacing its query" do
    request =
      ReqLLM.HTTP.Request.new(
        url: "https://offline.invalid",
        receive_timeout: 800,
        params: [owner: "provider"],
        retry: false
      )

    http = %{receive_timeout: 900, params: [owner: "caller"], retry: :stream}

    assert %ReqLLM.HTTP.Request{} =
             updated =
             ReqLLM.Provider.HTTPRequest.stream_request(request,
               receive_timeout: 850,
               http_options: http
             )

    assert updated.options.receive_timeout == 900
    assert updated.params == request.params
    assert updated.options.retry == :stream
    refute Map.has_key?(updated.options, :params)
    assert ReqLLM.Provider.HTTPRequest.stream_request(updated, http_options: http) == updated
  end

  test "a changed attempt uses the updated request and preserves Finch metadata", %{context: ctx} do
    hook = fn request ->
      request
      |> ReqLLM.HTTP.Request.put_header("x-tenant", "new")
      |> ReqLLM.HTTP.Request.put_option(:receive_timeout, 5678)
    end

    opts =
      [http_options: [before_attempt: hook, retry: false, params: [extra: "ignored"]]] ++ @opts

    assert {:ok, prepared, _, _} =
             FinchClient.prepare_stream_request(Native, @model, ctx, opts, ReqLLM.Finch)

    assert prepared.finch_request.query == "trace=a&trace=b"
    assert prepared.finch_request.pool_tag == :migration
    assert prepared.finch_request.private == %{tag: 1}
    assert {"x-tenant", "new"} in prepared.finch_request.headers
    assert prepared.finch_options[:receive_timeout] == 5678
    assert prepared.request.options.retry == false
  end

  @tag capture_log: true
  test "an explicit stream failure never falls back to the default URL", %{context: ctx} do
    assert {:error, {:provider_build_failed, :declined}} =
             FinchClient.build_stream_request(Native, @model, ctx, [action: :error], ReqLLM.Finch)

    assert {:error, {:provider_build_failed, %Provider{} = error}} =
             FinchClient.build_stream_request(
               Native,
               @model,
               ctx,
               [action: :invalid],
               ReqLLM.Finch
             )

    assert Exception.message(error) =~ "Finch.Request"
    refute Exception.message(error) =~ "secret"
  end
end
