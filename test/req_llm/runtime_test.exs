defmodule ReqLLM.RuntimeTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  defmodule Provider do
    def prepare_request(_operation, _model, _input, error: error), do: {:error, error}

    def prepare_request(operation, model, input, opts) do
      send(opts[:owner], {:prepared, operation, model, input, opts})
      {:ok, opts[:request]}
    end

    def decode_response(_request, %HTTPResponse{body: body}) when is_binary(body) do
      {:ok, {:decoded, body}}
    end

    def decode_response(_request, %HTTPResponse{body: body}) do
      {:ok, body}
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

  test "executes the provider's HTTP pipeline before applying the operation result policy" do
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    input = <<0, 1, 255>>
    schema = NimbleOptions.new!(value: [type: :string])
    stub = {__MODULE__, :execute_pipeline}

    HTTPTest.expect(stub, fn %Request{} = req ->
      assert Request.get_header(req, "x-provider") == "prepared"
      HTTPTest.text(202, "wire response")
    end)

    request =
      Request.new(
        url: "https://runtime.example",
        before_attempt: &Request.put_header(&1, "x-provider", "prepared"),
        adapter: {HTTPTest, stub}
      )

    opts = [owner: self(), request: request, schema: schema, duplicate: 1, duplicate: 2]

    input_plan = %RequestPlan.Input{operation: :ocr, model: model, input: input, options: opts}
    assert {:ok, plan} = RequestPlan.from_input(input_plan, Provider, :finch)
    result_ref = make_ref()

    policy = fn %HTTPResponse{status: 202, body: {:decoded, "wire response"}} ->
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
    stub = {__MODULE__, :prepare_once}

    HTTPTest.stub(stub, fn %Request{} = req ->
      send(owner, {:sent, Request.get_header(req, "x-operation")})
      HTTPResponse.new(status: 202, body: :provider_result)
    end)

    request = Request.new(url: "https://runtime.example", adapter: {HTTPTest, stub})

    opts = [owner: owner, request: request, schema: schema, duplicate: 1, duplicate: 2]

    input_plan = %RequestPlan.Input{operation: :video, model: model, input: :input, options: opts}
    assert {:ok, plan} = RequestPlan.from_input(input_plan, Provider, :finch)
    assert {:ok, %Request{} = prepared} = Runtime.prepare(plan, :input)
    assert prepared.url == "https://runtime.example"
    assert_receive {:prepared, :video, ^model, :input, ^opts}
    refute_received {:sent, _}

    prepared = Request.put_header(prepared, "x-operation", "transformed")

    for _ <- 1..2 do
      assert {:ok, :operation_result} =
               Runtime.execute_prepared(prepared, :infinity, fn
                 %HTTPResponse{status: 202, body: :provider_result} -> {:ok, :operation_result}
               end)

      assert_receive {:sent, "transformed"}
    end

    refute_received {:prepared, _, _, _, _}
  end

  test "executes a planned in-process stream through the runtime" do
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}
    {:ok, context} = ReqLLM.Context.normalize("Hello")
    opts = [owner: self(), operation: :chat]

    input_plan = %RequestPlan.Input{
      operation: :chat,
      model: model,
      input: context,
      options: opts
    }

    assert {:ok, plan} = RequestPlan.from_input(input_plan, StreamProvider, :in_process)

    assert {:ok, response} = Runtime.execute_stream(plan, context)
    assert ReqLLM.StreamResponse.text(response) == "planned stream"
    assert ReqLLM.StreamResponse.finish_reason(response) == :stop
    assert_receive {:stream_started, ^model, ^context, ^opts}
  end

  test "passes completed HTTP errors to the result policy unchanged" do
    response = HTTPResponse.new(status: 422, body: %{"error" => "invalid input"})
    stub = {__MODULE__, :http_error}

    HTTPTest.expect(stub, fn _req -> response end)

    request = Request.new(url: "https://runtime.example", adapter: {HTTPTest, stub})

    assert {:error, {:operation_error, ^response}} =
             Runtime.execute_prepared(request, :infinity, fn response ->
               {:error, {:operation_error, response}}
             end)
  end

  test "passes preparation errors through without sending or applying the policy" do
    error = ReqLLM.Error.Invalid.Parameter.exception(parameter: "provider preparation failed")
    model = %LLMDB.Model{provider: :runtime_test, id: "outside-the-catalog"}

    input_plan = %RequestPlan.Input{
      operation: :speech,
      model: model,
      input: :input,
      options: [error: error]
    }

    assert {:ok, plan} = RequestPlan.from_input(input_plan, Provider, :finch)

    assert Runtime.prepare(plan, :input) == {:error, error}

    assert Runtime.execute(plan, :input, :infinity, fn _ -> flunk("unexpected result policy") end) ==
             {:error, error}
  end

  test "wraps transport errors without applying the policy" do
    error = %Mint.TransportError{reason: :closed}
    stub = {__MODULE__, :transport_error}

    HTTPTest.expect(stub, fn _req -> {:error, error} end)

    request =
      Request.new(
        url: "https://runtime.example",
        retry: false,
        adapter: {HTTPTest, stub}
      )

    assert {:error, %ReqLLM.Error.API.Request{cause: ^error}} =
             Runtime.execute_prepared(request, :infinity, fn _ ->
               flunk("unexpected result policy")
             end)
  end

  test "preserves expired deadlines without sending or applying the policy" do
    request =
      Request.new(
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
