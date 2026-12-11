defmodule ReqLLM.OpenAI.Responses.BackgroundTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Error, Response, Tool, ToolCall}
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.OpenAI.Responses.Background

  @fixtures Path.expand("../../../../support/fixtures/openai/background/responses.json", __DIR__)
  @model "openai:gpt-6.1-terra"
  @opts [
    api_key: "test-project-key",
    http_options: [
      adapter: {HTTPTest, __MODULE__},
      headers: [{"openai-project", "proj_background"}]
    ]
  ]
  @background_opts [completion_window: "8h", continuation_id: "review-doc1"]

  setup do
    %{fixture: @fixtures |> File.read!() |> Jason.decode!()}
  end

  test "submits, resumes from a saved ID and sends the resulting tool output", %{fixture: fixture} do
    tool =
      Tool.new!(
        name: "lookup",
        description: "Fetch a document",
        parameter_schema: [id: [type: :string, required: true]],
        callback: fn _ -> flunk("the client must leave local tool execution to the caller") end
      )

    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses")
      body = request_body(req)

      assert %{
               "background" => true,
               "stream" => false,
               "store" => false,
               "service_tier" => "default",
               "model" => "gpt-6.1-terra",
               "background_options" => %{
                 "completion_window" => "8h",
                 "continuation_id" => "review-doc1"
               },
               "tools" => [%{"name" => "lookup", "type" => "function"}]
             } = body

      assert Enum.any?(body["input"], fn item -> item["role"] == "user" end)
      HTTPTest.json(fixture["queued"])
    end)

    HTTPTest.expect(__MODULE__, fn req ->
      uri = assert_request(req, :get, "/v1/responses/resp_lookup")

      assert URI.query_decoder(uri.query || "") |> Enum.to_list() ==
               [{"include[]", "reasoning.encrypted_content"}]

      HTTPTest.json(fixture["completed"])
    end)

    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses")
      body = request_body(req)

      assert %{
               "previous_response_id" => "resp_lookup",
               "store" => false,
               "background_options" => %{
                 "completion_window" => "8h",
                 "continuation_id" => "review-doc1"
               },
               "input" => [
                 %{
                   "type" => "function_call_output",
                   "call_id" => "call_lookup",
                   "output" => "Signed document"
                 }
               ]
             } = body

      HTTPTest.json(fixture["follow_up"])
    end)

    prompt = Context.new([Context.system("Check approvals."), Context.user("Review doc1.")])
    submit_opts = @opts ++ [tools: [tool], background_options: @background_opts]

    assert {:ok,
            %Response{
              id: id,
              usage: nil,
              finish_reason: nil,
              provider_meta: %{"status" => "queued"}
            }} =
             Background.submit(@model, prompt, submit_opts)

    saved = Jason.encode!(%{id: id, completion_window: "8h"})
    caller = self()

    result =
      Task.async(fn ->
        HTTPTest.allow(__MODULE__, caller, self())
        %{"id" => id, "completion_window" => window} = Jason.decode!(saved)

        Background.retrieve(
          id,
          @opts ++ [completion_window: window, include: ["reasoning.encrypted_content"]]
        )
      end)

    assert {:ok, %Response{finish_reason: :tool_calls} = completed} = Task.await(result)
    assert completed.provider_meta["status"] == "completed"
    assert completed.provider_meta["output"] == fixture["completed"]["output"]
    assert completed.provider_meta["usage"] == fixture["completed"]["usage"]
    assert [%ToolCall{id: "call_lookup"} = call] = Response.tool_calls(completed)
    assert ToolCall.name(call) == "lookup"

    assert %{input_tokens: 100, output_tokens: 20, reasoning_tokens: 5} =
             Response.usage(completed)

    assert_in_delta completed.usage.total_cost, 0.00012, 1.0e-10

    output = Context.tool_result(call.id, "Signed document")

    assert {:ok, %Response{id: "resp_follow_up", provider_meta: %{"status" => "in_progress"}}} =
             Background.submit(
               @model,
               output,
               submit_opts ++ [previous_response_id: completed.id]
             )
  end

  test "preserves the provider's terminal status and details", %{fixture: fixture} do
    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses/resp_lookup/cancel")
      assert request_body(req, :raw) == ""
      HTTPTest.json(fixture["cancelled"])
    end)

    for status <- ["failed", "incomplete"] do
      HTTPTest.expect(__MODULE__, fn req ->
        assert_request(req, :get, "/v1/responses/resp_#{status}")
        HTTPTest.json(fixture[status])
      end)
    end

    assert {:ok, %Response{finish_reason: :cancelled, provider_meta: %{"status" => "cancelled"}}} =
             Background.cancel("resp_lookup", @opts)

    assert {:ok,
            %Response{
              finish_reason: :error,
              error: detail,
              provider_meta: %{"status" => "failed"}
            }} =
             Background.retrieve("resp_failed", @opts)

    assert detail == fixture["failed"]["error"]

    assert {:ok,
            %Response{provider_meta: %{"status" => "incomplete", "incomplete_details" => details}} =
              incomplete} =
             Background.retrieve("resp_incomplete", @opts)

    assert details == %{"reason" => "max_output_tokens"}
    assert Response.text(incomplete) == "Partial answer"
    assert %{output_tokens: 20, pricing: %{status: :unknown}} = incomplete.usage
    refute Map.has_key?(incomplete.usage, :total_cost)
  end

  test "defaults to soonest and allows explicit storage", %{fixture: fixture} do
    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses")
      body = request_body(req)
      assert body["background_options"] == %{"completion_window" => "soonest"}
      assert body["store"] == true
      refute Map.has_key?(body, "service_tier")
      HTTPTest.json(fixture["queued"])
    end)

    assert {:ok, %Response{}} =
             Background.submit(@model, "Check approvals.", @opts ++ [store: true])
  end

  test "validates nonstreaming Standard requests and preserves service eligibility errors", %{
    fixture: fixture
  } do
    opts = @opts ++ [background_options: [completion_window: "2h"]]

    assert {:error,
            %Error.Invalid.Parameter{parameter: "background responses use nonstreaming HTTP"}} =
             Background.submit(@model, "Review docs.", opts ++ [stream?: true])

    assert {:error, %Error.Invalid.Parameter{parameter: reason}} =
             Background.submit(
               @model,
               "Review docs.",
               opts ++ [provider_options: [service_tier: "flex"]]
             )

    assert reason =~ "requires service_tier"

    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses")
      body = request_body(req)
      assert %{"completion_window" => "2h"} = body["background_options"]
      assert body["service_tier"] == "default"
      HTTPTest.json(400, fixture["discounted_window_rejected"])
    end)

    model = %{provider: :openai, id: "example-model"}

    assert {:error, %Error.API.Request{status: 400, response_body: rejection}} =
             Background.submit(model, "Review docs.", opts)

    assert rejection == fixture["discounted_window_rejected"]
  end

  test "keeps usage when a discounted tariff cannot be resolved", %{fixture: fixture} do
    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :get, "/v1/responses/resp_lookup")
      payload = Map.put(fixture["completed"], "model", "unknown-model")
      HTTPTest.json(payload)
    end)

    assert {:ok, %Response{usage: usage}} =
             Background.retrieve("resp_lookup", @opts ++ [completion_window: "2h"])

    assert %{input_tokens: 100, output_tokens: 20, pricing: %{status: :unknown}} = usage
    refute Map.has_key?(usage, :total_cost)
  end

  test "does not resubmit when a create response is lost" do
    HTTPTest.expect(__MODULE__, fn req ->
      assert_request(req, :post, "/v1/responses")
      HTTPTest.transport_error(:closed)
    end)

    assert {:error, %Mint.TransportError{reason: :closed}} =
             Background.submit(@model, "Review docs.", @opts)
  end

  defp request_body(req, format \\ :json) do
    raw =
      case req.body do
        nil -> ""
        body -> IO.iodata_to_binary(body)
      end

    if format == :json, do: Jason.decode!(raw), else: raw
  end

  defp assert_request(req, method, path) do
    uri = Request.build_uri(req)
    assert req.method == method
    assert uri.path == path
    assert Request.get_header(req, "authorization") == "Bearer test-project-key"
    assert Request.get_header(req, "openai-project") == "proj_background"
    uri
  end
end
