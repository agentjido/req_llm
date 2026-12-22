defmodule ReqLLM.Providers.OpenAICodex.TransportTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAICodex

  @model_spec "openai_codex:gpt-5.3-codex-spark"

  setup do
    {:ok, model} = ReqLLM.model(@model_spec)
    {:ok, model: model, context: ReqLLM.context([ReqLLM.Context.user("Hello")])}
  end

  describe "prepare_request/4 and attach/3" do
    test "rejects operations the Codex backend does not implement", %{model: model} do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               OpenAICodex.prepare_request(:rerank, model, "Hello", [])

      assert message =~ "operation: :rerank not supported"
    end

    test "attach refuses models from another provider" do
      {:ok, openai_model} = ReqLLM.model("openai:gpt-5")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        OpenAICodex.attach(Req.new(), openai_model,
          provider_options: [access_token: jwt_with_account_id("acct")]
        )
      end
    end

    test "an explicit chatgpt_account_id overrides the account in the token", %{model: model} do
      {:ok, request} =
        OpenAICodex.prepare_request(:chat, model, "Hello",
          provider_options: [
            access_token: jwt_with_account_id("acct_token"),
            chatgpt_account_id: "acct_explicit"
          ]
        )

      assert request.headers["chatgpt-account-id"] == ["acct_explicit"]
    end

    test "requires a ChatGPT account id when the token does not carry one", %{model: model} do
      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/chatgpt_account_id/, fn ->
        OpenAICodex.prepare_request(:chat, model, "Hello",
          provider_options: [access_token: "opaque-token"]
        )
      end
    end
  end

  describe "retry policy" do
    setup %{model: model} do
      {:ok, request} =
        OpenAICodex.prepare_request(:chat, model, "Hello",
          provider_options: [access_token: jwt_with_account_id("acct_retry")]
        )

      {:ok, request: request, retry: request.options[:retry]}
    end

    test "retries transient transport errors with exponential backoff capped at eight seconds",
         %{request: request, retry: retry} do
      assert request.options[:max_retries] == 3
      assert request.options[:retry_log_level] == false

      error = %Req.TransportError{reason: :closed}
      assert retry.(request, error) == {:delay, 1_000}

      assert retry.(put_retry_count(request, 2), %Req.TransportError{reason: :timeout}) ==
               {:delay, 4_000}

      assert retry.(put_retry_count(request, 5), %Req.TransportError{reason: :econnrefused}) ==
               {:delay, 8_000}
    end

    test "retries rate limits and server errors but not client errors or other transport errors",
         %{request: request, retry: retry} do
      for status <- [429, 500, 502, 503, 504] do
        assert retry.(request, %Req.Response{status: status}) == {:delay, 1_000}
      end

      for status <- [400, 401, 404, 501] do
        refute retry.(request, %Req.Response{status: status})
      end

      refute retry.(request, %Req.TransportError{reason: :nxdomain})
    end

    test "max_retries is configurable", %{model: model} do
      {:ok, request} =
        OpenAICodex.prepare_request(:chat, model, "Hello",
          max_retries: 0,
          provider_options: [access_token: jwt_with_account_id("acct_retry")]
        )

      assert request.options[:max_retries] == 0
    end
  end

  describe "stream_transport/2" do
    test "uses HTTP SSE unless the websocket transport is requested", %{model: model} do
      assert OpenAICodex.stream_transport(model, []) == :http
      assert OpenAICodex.stream_transport(model, provider_options: []) == :http

      assert OpenAICodex.stream_transport(model,
               provider_options: [openai_stream_transport: :sse]
             ) == :http

      for transport <- [:websocket, "websocket"] do
        assert OpenAICodex.stream_transport(model,
                 provider_options: [openai_stream_transport: transport]
               ) == :websocket
      end
    end

    test "keeps the websocket transport when the reused session is gone", %{model: model} do
      session = spawn(fn -> :ok end)
      ref = Process.monitor(session)
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}

      assert OpenAICodex.stream_transport(model,
               provider_options: [
                 openai_stream_transport: :websocket,
                 openai_websocket_session: session
               ]
             ) == :websocket

      assert OpenAICodex.stream_transport(model,
               provider_options: [
                 openai_stream_transport: :websocket,
                 openai_websocket_session: :not_a_pid
               ]
             ) == :websocket
    end
  end

  describe "attach_stream/4 request shape" do
    test "appends the Codex path to a custom base URL only when it is missing", %{
      model: model,
      context: context
    } do
      for {base_url, expected_path} <- [
            {"https://proxy.example/api", "/api/codex/responses"},
            {"https://proxy.example/api/codex", "/api/codex/responses"},
            {"https://proxy.example/api/codex/", "/api/codex/responses"},
            {"https://proxy.example/api/codex/responses", "/api/codex/responses"}
          ] do
        {:ok, request} =
          OpenAICodex.attach_stream(
            model,
            context,
            [
              base_url: base_url,
              provider_options: [access_token: jwt_with_account_id("acct_url")]
            ],
            nil
          )

        assert request.host == "proxy.example"
        assert request.path == expected_path
      end
    end

    test "returns a request error instead of raising when the account id is missing", %{
      model: model,
      context: context
    } do
      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               OpenAICodex.attach_stream(
                 model,
                 context,
                 [provider_options: [access_token: "opaque-token"]],
                 nil
               )

      assert reason =~ "Failed to build OpenAI Codex streaming request"
      assert reason =~ "chatgpt_account_id"
    end

    test "websocket requests report the same failure as a request error", %{
      model: model,
      context: context
    } do
      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               OpenAICodex.attach_websocket_stream(model, context,
                 provider_options: [access_token: "opaque-token"]
               )

      assert reason =~ "Failed to build OpenAI Codex websocket request"
    end

    test "sends caller verbosity and parallel tool call settings", %{
      model: model,
      context: context
    } do
      for {verbosity, expected} <- [{:low, "low"}, {"high", "high"}] do
        body =
          stream_body(model, context,
            verbosity: verbosity,
            openai_parallel_tool_calls: false
          )

        assert body["text"] == %{"verbosity" => expected}
        assert body["parallel_tool_calls"] == false
      end

      assert stream_body(model, context, [])["parallel_tool_calls"] == true
    end

    test "builds instructions from text parts of system messages only", %{model: model} do
      context =
        ReqLLM.context([
          ReqLLM.Context.system([
            ReqLLM.Message.ContentPart.text("  Be concise. "),
            ReqLLM.Message.ContentPart.text("Cite sources.")
          ]),
          ReqLLM.Context.system("   "),
          ReqLLM.Context.user("Hello")
        ])

      body = stream_body(model, context, [])

      assert body["instructions"] == "Be concise. Cite sources."
      refute Enum.any?(body["input"], &(&1["role"] == "system"))
    end
  end

  describe "decode_response/1" do
    test "delegates JSON and error responses to the Responses API decoder", %{model: model} do
      req = %Req.Request{options: [model: model.id, context: ReqLLM.context("Hi")]}

      json = %{
        "id" => "resp_json",
        "object" => "response",
        "model" => model.id,
        "output_text" => "Hi there",
        "usage" => %{"input_tokens" => 2, "output_tokens" => 2}
      }

      {_req, decoded} = OpenAICodex.decode_response({req, %Req.Response{status: 200, body: json}})
      assert ReqLLM.Response.text(decoded.body) == "Hi there"

      error_body = %{"error" => %{"message" => "rate limited"}}

      {_req, error} =
        OpenAICodex.decode_response({req, %Req.Response{status: 429, body: error_body}})

      assert %ReqLLM.Error.API.Response{status: 429} = error
    end

    test "returns a response error instead of raising when the request carries no model id" do
      req = %Req.Request{options: [context: ReqLLM.context("Hi")]}
      body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"OK\"}\n\n"

      {_req, error} = OpenAICodex.decode_response({req, %Req.Response{status: 200, body: body}})

      assert %ReqLLM.Error.API.Response{status: 200, response_body: ^body} = error
      assert error.reason =~ "Failed to decode OpenAI Codex SSE response"
    end
  end

  describe "decode_stream_event/2" do
    test "returns only the chunks for a single event", %{model: model} do
      event = %{data: %{"type" => "response.output_text.delta", "delta" => "Hi"}}

      assert [%ReqLLM.StreamChunk{type: :content, text: "Hi"}] =
               OpenAICodex.decode_stream_event(event, model)
    end

    test "normalizes a response.incomplete event into a length finish", %{model: model} do
      event = %{
        data: %{
          "type" => "response.incomplete",
          "response" => %{
            "id" => "resp_cut",
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"}
          }
        }
      }

      assert [%ReqLLM.StreamChunk{type: :meta, metadata: metadata}] =
               OpenAICodex.decode_stream_event(event, model)

      assert metadata[:terminal?] == true
      assert metadata[:finish_reason] == :length
    end
  end

  defp stream_body(model, context, provider_opts) do
    {:ok, request} =
      OpenAICodex.attach_stream(
        model,
        context,
        [
          provider_options:
            Keyword.merge([access_token: jwt_with_account_id("acct_body")], provider_opts)
        ],
        nil
      )

    ReqLLM.Test.Helpers.json_body(request)
  end

  defp put_retry_count(request, count) do
    %{request | options: Map.put(request.options, :retry_count, count)}
  end

  defp jwt_with_account_id(account_id) do
    header =
      %{"alg" => "none", "typ" => "JWT"} |> Jason.encode!() |> Base.url_encode64(padding: false)

    payload =
      %{"https://api.openai.com/auth" => %{"chatgpt_account_id" => account_id}}
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    "#{header}.#{payload}.sig"
  end
end
