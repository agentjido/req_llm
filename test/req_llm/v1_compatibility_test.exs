defmodule ReqLLM.V1CompatibilityTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.{Context, ParamTransform, Response, StreamChunk, StreamResponse}
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Provider.{Defaults, Options}
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  @model %{provider: :openai, id: "gpt-4o"}
  @response %Response{model: "gpt-4o", id: "r1", context: Context.new()}
  @schema [name: [type: :string, required: true]]
  @offline [api_key: "offline", base_url: "http://127.0.0.1:1", max_retries: 0]

  test "Google returns exactly one object when transport completion follows provider STOP" do
    candidate = %{
      content: %{role: "model", parts: [%{text: ~s({"name":"Ada"})}]},
      finishReason: "STOP"
    }

    data = "data: " <> Jason.encode!(%{candidates: [candidate]}) <> "\n\n"

    for tail <- [[], [:done], [:done, :done]] do
      events =
        [{:status, 200}, {:headers, [{"content-type", "text/event-stream"}]}, {:data, data}] ++
          tail

      adapter = fn _req, acc, emit -> {:ok, Enum.reduce(events, acc, emit)} end
      opts = [http_options: [adapter: adapter]] ++ @offline

      assert {:ok, stream} =
               ReqLLM.stream_object("google:gemini-2.5-flash", "Name", @schema, opts)

      assert {:ok, response} = StreamResponse.to_response(stream)
      assert response.object == %{"name" => "Ada"}
      assert [%{function: %{name: "structured_output"}}] = Response.tool_calls(response)
    end
  end

  test "Azure structured output preserves stop unless a real action is present" do
    model = ReqLLM.model!("azure:gpt-5.1-codex-mini")
    output = StreamChunk.tool_call("structured_output", %{"name" => "Ada"}, %{id: "one"})
    action = StreamChunk.tool_call("lookup", %{"id" => 1}, %{id: "two"})

    for {chunks, expected} <- [
          {[output], :stop},
          {[action], :tool_calls},
          {[output, action], :tool_calls}
        ] do
      assert {:ok, response} =
               ResponseBuilder.build_response(chunks, %{finish_reason: :stop},
                 model: model,
                 context: Context.new()
               )

      assert response.finish_reason == expected
    end
  end

  test "Finch option helpers read a native V2 request" do
    request = ReqLLM.HTTP.Request.new(options: %{finch: [name: :pool, pool_timeout: 5]})
    assert Defaults.finch_option(request) == [finch: [name: :pool, pool_timeout: 5]]

    assert Defaults.finch_option(request, pool_timeout: 20) == [
             finch: [name: :pool, pool_timeout: 20]
           ]
  end

  test "legacy HTTP options reach the provider without a second copy" do
    http = [receive_timeout: 4321, pool_timeout: 5678, headers: [{"x-team", "search"}]]
    model = ReqLLM.model!(@model)

    for entry <- [http, Map.new(http)] do
      opts = [req_http_options: entry] ++ @offline

      assert {:ok, req} =
               ReqLLM.Providers.OpenAI.prepare_request(
                 :chat,
                 model,
                 Context.new([Context.user("sample")]),
                 opts
               )

      assert req.options.receive_timeout == 4321
      assert req.options.pool_timeout == 5678
      assert Enum.count(req.headers, &(&1 == {"x-team", "search"})) == 1
      refute Keyword.has_key?(req.private.options, :req_http_options)
      assert Map.new(req.private.options[:http_options]) == Map.new(http)
    end
  end

  test "legacy and new HTTP keys reject invalid mocks before any request" do
    owner = self()

    hook = fn req ->
      send(owner, :dispatched)
      req
    end

    for key <- [:req_http_options, :http_options],
        input <- [[plug: :private_stub], %{plug: :private_stub}],
        operation <- [:generate_text, :stream_text] do
      opts = [{key, input}, {:on_finch_request, hook} | @offline]

      assert {:error, %Parameter{parameter: reason}} =
               apply(ReqLLM, operation, [@model, "example", opts])

      assert reason =~ ":plug"
      assert reason =~ ":adapter"
      refute reason =~ "private_stub"
    end

    refute_received :dispatched
  end

  test "V1 adapters and Req callbacks cannot be mistaken for Finch options" do
    for key <- [:adapter, :request_steps, :response_steps, :retry, :error_steps] do
      assert {:error, %Parameter{parameter: reason}} =
               Options.normalize_http_options(req_http_options: [{key, "private"}])

      assert reason =~ inspect(key)
      refute reason =~ "private"
    end

    assert {:error, %Parameter{}} = Options.normalize_http_options(http_options: %{"plug" => 1})
    assert {:ok, []} = Options.normalize_http_options(req_http_options: nil)
  end

  test "V1 stream projections stay lazy and only expose the requested content" do
    chunks = [
      StreamChunk.text("hi"),
      StreamChunk.thinking("internal"),
      StreamChunk.tool_call("lookup", %{}),
      StreamChunk.tool_call("structured_output", %{id: 1})
    ]

    stream =
      Stream.map(chunks, fn chunk ->
        send(self(), :read)
        chunk
      end)

    response = %{@response | stream?: true, stream: stream}
    text = Response.text_stream(response)
    objects = Response.object_stream(response)
    refute_received :read
    assert Enum.to_list(text) == ["hi"]
    assert Enum.to_list(objects) == [%{id: 1}]

    for empty <- [@response, %{@response | stream?: true}, %{@response | stream: stream}] do
      assert Response.text_stream(empty) == []
      assert Response.object_stream(empty) == []
      assert Response.join_stream(empty) == {:ok, empty}
    end
  end

  test "stream joining merges usage, retains identity and reports enumeration errors" do
    chunks = [
      StreamChunk.text("a"),
      StreamChunk.text("b"),
      StreamChunk.meta(%{usage: %{output_tokens: 2}})
    ]

    original = %{@response | stream?: true, stream: chunks, usage: %{input_tokens: 5}}
    assert {:ok, joined} = Response.join_stream(original)

    assert %{
             stream?: false,
             stream: nil,
             id: "r1",
             usage: %{input_tokens: 5, output_tokens: 2, total_tokens: 7}
           } = joined

    assert Response.text(joined) == "ab"
    image = ReqLLM.Message.ContentPart.image(<<1>>, "image/png")

    assert {:ok, %{message: %{content: [^image]}, usage: %{input_tokens: 5}}} =
             Response.Stream.join([StreamChunk.content_part(image)], original)

    broken = Stream.map([1], fn _ -> raise "broken" end)

    assert {:error, %ReqLLM.Error.API.Stream{cause: %RuntimeError{}}} =
             Response.Stream.join(broken, original)
  end

  test "raw structured output is validated while decode_object_stream retains its V1 behavior" do
    raw = completion("structured_output", %{name: "Ada"})

    assert {:ok, %Response{object: %{"name" => "Ada"}}} =
             Response.decode_object(raw, @model, @schema)

    assert {:ok, %Response{}} = Response.decode_object_stream(raw, @model, :unused)

    assert {:error, %ReqLLM.Error.API.Response{status: 422, response_body: %{"name" => 1}}} =
             Response.decode_object(completion("structured_output", %{name: 1}), @model, @schema)

    assert {:error, %{reason: "No structured_output tool call found"}} =
             Response.decode_object(completion("lookup", %{}), @model, @schema)

    plain =
      put_in(raw, ["choices", Access.at(0), "message"], %{
        "role" => "assistant",
        "content" => "plain"
      })

    assert {:error, %{reason: "No structured output found in response"}} =
             Response.decode_object(plain, @model, @schema)
  end

  test "context wrapping leaves unwrapped and unknown providers alone" do
    context = Context.new([Context.user("hello")])
    assert Context.wrap(context, ReqLLM.model!(@model)) == context
    assert Context.wrap(context, %LLMDB.Model{provider: :unknown, id: "example"}) == context
  end

  test "provider helpers keep V1 stream aliases, explicit values and schema subsets" do
    opts = [
      stream?: true,
      temperature: 0.5,
      req_http_options: [],
      provider_options: [extra: true],
      custom: 1
    ]

    {standard, extra} = Options.extract_provider_options(opts)
    assert standard == [stream: true, temperature: 0.5, req_http_options: []]
    assert extra == [provider_options: [extra: true], custom: 1]
    assert Options.extract_generation_opts(opts) == standard
    assert Options.filter_generation_options(opts, [:temperature]) == [temperature: 0.5]
    assert Options.merge_with_defaults([temperature: 0.5], temperature: 1) == [temperature: 0.5]
    schema = Options.generation_subset_schema([:req_http_options])
    assert {:ok, [req_http_options: []]} = NimbleOptions.validate([req_http_options: []], schema)
    assert Defaults.default_display_name(ReqLLM.Providers.OpenAI) == "Openai"
    assert Defaults.default_display_name(ExampleProvider) == "Example"
  end

  test "parameter transforms retain the V1 order of warnings and mismatch rules" do
    steps = [
      {:drop, :unused, "drop"},
      {:rename, :limit, :max_tokens, "rename"},
      {:set_default, :size, 1, nil},
      {:validate, :size, &(&1 > 1), "small"},
      {:transform, :size, &(&1 + 1), "increment"}
    ]

    assert {[size: 2, max_tokens: 4], ["increment", "small", "rename", "drop"]} =
             ParamTransform.apply([unused: 1, limit: 4], steps)

    for {mode, expect} <- [fix: [n: 1], drop: [], error: [n: 0]] do
      assert {^expect, ["mismatch"]} =
               ParamTransform.apply([n: 0], [{:enforce_constant, :n, 1, mode, "mismatch"}])
    end

    assert {[], []} =
             ParamTransform.apply([], [
               {:transform, :n, &abs/1, nil},
               {:validate, :n, &is_integer/1, "err"}
             ])
  end

  defp completion(name, args) do
    call = %{
      "id" => "call_1",
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(args)}
    }

    message = %{"role" => "assistant", "content" => nil, "tool_calls" => [call]}

    %{
      "id" => "resp_1",
      "model" => "gpt-4o",
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "tool_calls"}]
    }
  end
end

defmodule ReqLLM.V1CustomProviderTest do
  use ExUnit.Case, async: false

  @moduletag contract: :provider_extension

  defmodule Wrapper do
    use ReqLLM.Provider, id: :v1_wrapped, default_base_url: "http://127.0.0.1:1"

    def wrap_context(context), do: {:wrapped, context}

    @impl true
    def decode_response(_request, response) do
      context = ReqLLM.Context.new()
      message = %ReqLLM.Message{role: :assistant, content: [], tool_calls: response.body}
      {:ok, %ReqLLM.Response{model: "example", id: "r2", context: context, message: message}}
    end
  end

  test "a provider can wrap the context and return V1 flat tool calls" do
    ReqLLM.Providers.register!(Wrapper)
    on_exit(fn -> ReqLLM.Providers.unregister(:v1_wrapped) end)
    model = %LLMDB.Model{provider: :v1_wrapped, id: "example"}
    context = ReqLLM.Context.new()
    assert ReqLLM.Context.wrap(context, model) == {:wrapped, context}

    calls = [
      %{name: "other", arguments: %{}},
      %{name: "structured_output", arguments: %{name: "Ada"}}
    ]

    assert {:ok, %{object: %{name: "Ada"}}} =
             ReqLLM.Response.decode_object(calls, model, name: [type: :string, required: true])
  end
end
