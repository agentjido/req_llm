defmodule ReqLLM.ExternalProviderCallbacksTest do
  @moduledoc """
  Characterizes the callback order and inputs a third-party provider sees today.

  The provider is defined outside the first-party namespace, uses only the public
  `ReqLLM.Provider` callbacks, is registered with `ReqLLM.Providers`, and is driven
  through the public `generate_text/3`, `generate_object/4` and `stream_text/3`.
  Every callback records its arguments and then runs the inherited default, so the
  recorded inputs are exactly what an external provider receives.

  This records current behavior, not desired behavior. Later runtime changes must
  keep these inputs for external providers.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.ProviderRegistration

  @moduletag contract: :provider_extension

  @provider :external_callbacks
  @finch ReqLLM.Finch
  @text_model %{provider: @provider, id: "probe-model"}
  @object_schema [count: [type: :integer, required: true]]

  defmodule Recorder do
    @moduledoc false
    @table :external_provider_callbacks_recorder

    def create_table, do: :ets.new(@table, [:named_table, :public, :ordered_set])
    def reset, do: :ets.delete_all_objects(@table)

    def record(name, args) do
      initial_call = Process.get(:"$initial_call")
      :ets.insert(@table, {System.unique_integer([:monotonic]), name, self(), initial_call, args})
    end

    def initial_calls(name) do
      for {_seq, ^name, _pid, initial_call, _args} <- :ets.tab2list(@table), do: initial_call
    end

    def calls,
      do:
        Enum.map(:ets.tab2list(@table), fn {_seq, name, pid, _initial_call, args} ->
          {name, pid, args}
        end)

    def names, do: Enum.map(calls(), fn {name, _pid, _args} -> name end)

    def args(name) do
      for {^name, _pid, args} <- calls(), do: args
    end

    def pids(name) do
      for {^name, pid, _args} <- calls(), do: pid
    end
  end

  defmodule ExternalProvider do
    use ReqLLM.Provider,
      id: :external_callbacks,
      default_base_url: "https://external.example/v1",
      default_env_key: "EXTERNAL_CALLBACKS_API_KEY"

    @provider_schema [external_option: [type: :string]]

    def prepare_request(operation, model, input, opts) do
      Recorder.record(:prepare_request, [operation, model, input, opts])
      super(operation, model, input, opts)
    end

    def attach(request, model, opts) do
      Recorder.record(:attach, [request, model, opts])
      super(request, model, opts)
    end

    def translate_options(operation, model, opts) do
      Recorder.record(:translate_options, [operation, model, opts])
      super(operation, model, opts)
    end

    def encode_body(request) do
      Recorder.record(:encode_body, [request])
      super(request)
    end

    def decode_response(request_response) do
      Recorder.record(:decode_response, [request_response])
      super(request_response)
    end

    def extract_usage(body, model) do
      Recorder.record(:extract_usage, [body, model])
      super(body, model)
    end

    def attach_stream(model, context, opts, finch_name) do
      Recorder.record(:attach_stream, [model, context, opts, finch_name])
      super(model, context, opts, finch_name)
    end

    def decode_stream_event(event, model) do
      Recorder.record(:decode_stream_event, [event, model])
      super(event, model)
    end
  end

  defmodule CacheBackend do
    @behaviour ReqLLM.Cache

    @impl ReqLLM.Cache
    def generate_key(_model, _request, _opts), do: :external_key

    @impl ReqLLM.Cache
    def get(_key, _opts), do: {:error, :not_found}

    @impl ReqLLM.Cache
    def put(_key, _value, _ttl, _opts), do: :ok

    @impl ReqLLM.Cache
    def delete(_key, _opts), do: :ok
  end

  defmodule StreamEndpoint do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      send(
        Keyword.fetch!(opts, :owner),
        {:wire, conn.method, conn.request_path, conn.req_headers}
      )

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      with {:ok, conn} <-
             Plug.Conn.chunk(
               conn,
               ~s(data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"Hello"}}]}\n\n)
             ),
           {:ok, conn} <- Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
        conn
      else
        {:error, :closed} -> conn
      end
    end
  end

  setup_all do
    Recorder.create_table()
    :ok
  end

  setup do
    Recorder.reset()
    ProviderRegistration.register_provider(ExternalProvider)
    :ok
  end

  describe "generate_text" do
    test "calls the provider callbacks in this order" do
      assert {:ok, response} = generate_text(@text_model, caller_options())
      assert ReqLLM.Response.text(response) == "Hello"

      assert Recorder.names() == [
               :prepare_request,
               :translate_options,
               :attach,
               :encode_body,
               :decode_response,
               :extract_usage
             ]
    end

    test "runs every callback in the calling process when no total_timeout is set" do
      assert {:ok, _response} =
               generate_text(@text_model, Keyword.delete(caller_options(), :total_timeout))

      assert Enum.all?(Recorder.calls(), fn {_name, pid, _args} -> pid == self() end)
    end

    test "runs the request pipeline callbacks in one separate process when total_timeout is set" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      caller = self()
      assert Recorder.pids(:prepare_request) == [caller]
      assert Recorder.pids(:translate_options) == [caller]
      assert Recorder.pids(:attach) == [caller]

      assert [task] = Enum.uniq(Recorder.pids(:encode_body) ++ Recorder.pids(:decode_response))
      refute task == caller
      assert Recorder.pids(:extract_usage) == [task]
    end

    test "prepare_request receives the operation, model, context and the caller's options" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert [[:chat, model, context, opts]] = Recorder.args(:prepare_request)

      assert %LLMDB.Model{
               provider: @provider,
               id: "probe-model",
               model: "probe-model",
               provider_model_id: "probe-model"
             } = model

      assert [
               %ReqLLM.Message{role: :system, content: [%{text: "Be brief"}]},
               %ReqLLM.Message{role: :user, content: [%{text: "Hello"}]}
             ] = context.messages

      assert opts == expected_buffered_options()
    end

    test "translate_options receives the processed options with defaults and flat provider options" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert [[:chat, %LLMDB.Model{id: "probe-model"}, opts]] = Recorder.args(:translate_options)

      assert Enum.sort(opts) ==
               Enum.sort(
                 on_unsupported: :warn,
                 tool_call_id_compat: :auto,
                 stream: false,
                 n: 1,
                 json_repair: true,
                 cache_options: [],
                 temperature: 0.5,
                 max_tokens: 64,
                 system_prompt: "Be brief",
                 total_timeout: 5_000,
                 receive_timeout: 7_000,
                 max_retries: 0,
                 external_option: "ext"
               )
    end

    test "attach receives the Req request carrying req_http_options and the processed options" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert [[%Req.Request{} = request, %LLMDB.Model{id: "probe-model"}, opts]] =
               Recorder.args(:attach)

      assert request.method == :post
      assert request.url.path == "/chat/completions"
      assert request.headers == %{"x-custom" => ["1"]}
      assert request.options.plug == {Req.Test, __MODULE__}
      assert request.options.base_url == "https://external.example/v1"
      assert request.options.receive_timeout == 7_000
      assert request.options.model == "probe-model"

      assert opts[:api_key] == "external-key"
      assert opts[:base_url] == "https://external.example/v1"
      assert opts[:external_option] == "ext"
      assert opts[:provider_options] == [external_option: "ext"]
      assert opts[:req_http_options] == buffered_http_options()
      assert %ReqLLM.Context{} = opts[:context]
    end

    test "decode_response receives the request and the raw response" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert [[{%Req.Request{}, %Req.Response{status: 200, body: %{"id" => "external-1"}}}]] =
               Recorder.args(:decode_response)
    end

    test "extract_usage receives the decoded response and the model" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert [[%ReqLLM.Response{id: "external-1"}, %LLMDB.Model{id: "probe-model"}]] =
               Recorder.args(:extract_usage)
    end

    test "authorization and custom headers reach the wire" do
      assert {:ok, _response} = generate_text(@text_model, caller_options())

      assert_receive {:wire, headers}
      assert {"authorization", "Bearer external-key"} in headers
      assert {"x-custom", "1"} in headers
      assert {"content-type", "application/json"} in headers
    end

    test "string, inline map and resolved struct model specs reach the provider as one model" do
      {:ok, resolved} = ReqLLM.model(@text_model)

      for spec <- [@text_model, "#{@provider}:probe-model", resolved] do
        Recorder.reset()
        assert {:ok, _response} = quietly(fn -> generate_text(spec, caller_options()) end)
        assert [[:chat, ^resolved, _context, _opts]] = Recorder.args(:prepare_request)
      end
    end
  end

  describe "generate_object" do
    test "prepare_request receives the object operation and the compiled schema first" do
      assert {:ok, response} = generate_object(@text_model)
      assert ReqLLM.Response.object(response) == %{"count" => 7}

      assert [[:object, %LLMDB.Model{id: "probe-model"}, %ReqLLM.Context{}, opts]] =
               Recorder.args(:prepare_request)

      assert [
               compiled_schema: %{schema: @object_schema, compiled: %NimbleOptions{}},
               api_key: "external-key",
               req_http_options: _http_options
             ] = opts
    end

    test "translate_options sees a chat operation with the structured-output tool forced" do
      assert {:ok, _response} = generate_object(@text_model)

      assert [[:chat, %LLMDB.Model{id: "probe-model"}, opts]] = Recorder.args(:translate_options)

      assert opts[:max_tokens] == 4_096
      assert opts[:tool_choice] == %{function: %{name: "structured_output"}, type: "function"}
      assert [%ReqLLM.Tool{name: "structured_output"}] = opts[:tools]
      refute Keyword.has_key?(opts, :compiled_schema)
    end
  end

  describe "stream_text" do
    test "calls only the streaming callbacks, in this order, outside the calling process" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert Recorder.names() == [
               :attach_stream,
               :translate_options,
               :encode_body,
               :decode_stream_event,
               :decode_stream_event
             ]

      [server] = Enum.uniq(Recorder.pids(:attach_stream))
      refute server == self()
      assert Enum.uniq(Recorder.pids(:translate_options)) == [server]
      assert Enum.uniq(Recorder.pids(:encode_body)) == [server]
      assert Recorder.pids(:decode_stream_event) == [server, server]

      for callback <- [:attach_stream, :translate_options, :encode_body, :decode_stream_event] do
        assert Enum.uniq(Recorder.initial_calls(callback)) == [{ReqLLM.StreamServer, :init, 1}]
      end
    end

    test "attach_stream receives the model, context, Finch name and the caller's options unprocessed" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert [[model, context, opts, @finch]] = Recorder.args(:attach_stream)
      assert %LLMDB.Model{provider: @provider, id: "probe-model"} = model

      assert [
               %ReqLLM.Message{role: :system, content: [%{text: "Be brief"}]},
               %ReqLLM.Message{role: :user, content: [%{text: "Hello"}]}
             ] = context.messages

      assert {on_finch_request, opts} = Keyword.pop(opts, :on_finch_request)
      assert is_function(on_finch_request, 1)
      assert opts == expected_stream_options()
    end

    test "translate_options receives the processed options with stream enabled" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert [[:chat, %LLMDB.Model{id: "probe-model"}, opts]] = Recorder.args(:translate_options)

      assert Enum.sort(opts) ==
               Enum.sort(
                 on_unsupported: :warn,
                 tool_call_id_compat: :auto,
                 stream: true,
                 n: 1,
                 json_repair: true,
                 cache_options: [],
                 temperature: 0.5,
                 max_tokens: 64,
                 system_prompt: "Be brief",
                 total_timeout: 5_000,
                 receive_timeout: 7_000,
                 max_retries: 0,
                 external_option: "ext"
               )
    end

    test "encode_body receives a placeholder request, not the request sent on the wire" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert [[%Req.Request{} = request]] = Recorder.args(:encode_body)
      assert URI.to_string(request.url) == "https://example.com/temp"
    end

    test "decode_stream_event receives each decoded SSE event and the model" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert [
               [%{data: %{"id" => "chatcmpl-1"}}, %LLMDB.Model{id: "probe-model"}],
               [%{data: "[DONE]"}, %LLMDB.Model{id: "probe-model"}]
             ] = Recorder.args(:decode_stream_event)
    end

    test "authorization and custom headers reach the wire" do
      assert {:ok, "Hello"} = stream_text(@text_model, caller_options())

      assert_receive {:wire, "POST", "/v1/chat/completions", headers}, 1_000
      assert {"authorization", "Bearer external-key"} in headers
      assert {"x-custom", "1"} in headers
      assert {"accept", "text/event-stream"} in headers
      assert {"content-type", "application/json"} in headers
    end

    test "string, inline map and resolved struct model specs reach the provider as one model" do
      {:ok, resolved} = ReqLLM.model(@text_model)

      for spec <- [@text_model, "#{@provider}:probe-model", resolved] do
        Recorder.reset()
        assert {:ok, "Hello"} = quietly(fn -> stream_text(spec, caller_options()) end)
        assert [[^resolved, _context, _opts, @finch]] = Recorder.args(:attach_stream)
      end
    end
  end

  defp quietly(fun) do
    parent = self()
    ExUnit.CaptureIO.capture_io(:stderr, fn -> send(parent, {:quiet_result, fun.()}) end)

    receive do
      {:quiet_result, result} -> result
    end
  end

  defp caller_options do
    [
      api_key: "external-key",
      temperature: 0.5,
      max_tokens: 64,
      system_prompt: "Be brief",
      provider_options: %{@provider => %{external_option: "ext"}},
      total_timeout: 5_000,
      pricing_context: %{pricing_period: "peak"},
      cache: CacheBackend,
      cache_ttl: 60,
      cache_options: [table: :unused],
      receive_timeout: 7_000,
      max_retries: 0,
      telemetry: [conversation_id: "conv-1"]
    ]
  end

  defp forwarded_options do
    [
      provider_options: [external_option: "ext"],
      api_key: "external-key",
      temperature: 0.5,
      max_tokens: 64,
      system_prompt: "Be brief",
      total_timeout: 5_000,
      receive_timeout: 7_000,
      max_retries: 0,
      telemetry: [conversation_id: "conv-1"]
    ]
  end

  defp expected_buffered_options do
    forwarded_options() ++ [req_http_options: buffered_http_options()]
  end

  defp expected_stream_options do
    forwarded_options() ++ [req_http_options: [headers: [{"x-custom", "1"}]]]
  end

  defp buffered_http_options do
    [plug: {Req.Test, __MODULE__}, headers: [{"x-custom", "1"}]]
  end

  defp generate_text(model, opts) do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(owner, {:wire, conn.req_headers})
      Req.Test.json(conn, completion("assistant", "content", "Hello"))
    end)

    ReqLLM.generate_text(model, "Hello", opts ++ [req_http_options: buffered_http_options()])
  end

  defp generate_object(model) do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(
        conn,
        completion("assistant", "tool_calls", [
          %{
            "id" => "call-1",
            "type" => "function",
            "function" => %{"name" => "structured_output", "arguments" => ~s({"count":7})}
          }
        ])
      )
    end)

    ReqLLM.generate_object(model, "Hello", @object_schema,
      api_key: "external-key",
      req_http_options: buffered_http_options()
    )
  end

  defp stream_text(model, opts) do
    server =
      start_supervised!(
        {Bandit, plug: {StreamEndpoint, owner: self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    redirect = fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end

    with {:ok, %StreamResponse{} = response} <-
           ReqLLM.stream_text(
             model,
             "Hello",
             opts ++
               [on_finch_request: redirect, req_http_options: [headers: [{"x-custom", "1"}]]]
           ) do
      {:ok, StreamResponse.text(response)}
    end
  end

  defp completion(role, field, value) do
    %{
      "id" => "external-1",
      "model" => "probe-model",
      "choices" => [%{"message" => %{"role" => role, field => value}, "finish_reason" => "stop"}],
      "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
    }
  end
end
