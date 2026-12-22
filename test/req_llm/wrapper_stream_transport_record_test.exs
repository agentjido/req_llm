defmodule ReqLLM.WrapperStreamTransportRecordTest do
  @moduledoc """
  Characterizes how the Azure and Amazon Bedrock wrapper providers start a
  streamed chat request today, and which transport each decision point records.

  Each case runs `ReqLLM.stream_text/3` against a local Bandit endpoint through
  `on_finch_request`, with fake credentials. It records the provider's stream
  transport, the stream plan, the `ReqLLM.plan/3` diagnostic, request telemetry,
  the request plan attached to the Finch request, the wrapped API route the
  endpoint received and the decoded text. The assertions record current
  behavior, not desired behavior.

  Today every wrapper case starts over Finch, and the provider, the stream plan
  and telemetry agree on it. Neither wrapper attaches a request plan to its Finch
  request. Both are outside `ReqLLM.plan/3`'s current provider scope, which
  defines execution surfaces only for `:openai` and `:anthropic`, so Azure models
  get the generic invalid-plan error. The catalog marks the Bedrock Claude model
  `catalog_only`, so `ReqLLM.plan/3` rejects it for that first (#1364); with the
  flag false it gets the same generic error as Azure. `stream_text/3` still
  executes the catalog-only model through the registered provider. Whether it
  should enforce `catalog_only` is not decided here.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan
  alias ReqLLM.StreamResponse

  @moduletag :capture_log

  defmodule Endpoint do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(opts[:owner], {:endpoint, conn.request_path, conn.query_string, Jason.decode!(body)})

      conn =
        conn
        |> Plug.Conn.put_resp_content_type(opts[:content_type])
        |> Plug.Conn.send_chunked(200)

      Enum.reduce(opts[:chunks], conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end
  end

  defmodule FinchProbe do
    @behaviour ReqLLM.FinchRequestAdapter

    @impl true
    def call(request) do
      send(
        Application.fetch_env!(:req_llm, :wrapper_stream_record_owner),
        {:finch_request, request.method, request.private[:req_llm_request_plan]}
      )

      request
    end
  end

  setup do
    Application.put_env(:req_llm, :wrapper_stream_record_owner, self())
    previous_adapter = Application.fetch_env(:req_llm, :finch_request_adapter)
    Application.put_env(:req_llm, :finch_request_adapter, FinchProbe)

    on_exit(fn ->
      Application.delete_env(:req_llm, :wrapper_stream_record_owner)

      case previous_adapter do
        {:ok, adapter} -> Application.put_env(:req_llm, :finch_request_adapter, adapter)
        :error -> Application.delete_env(:req_llm, :finch_request_adapter)
      end
    end)

    handler = "wrapper-stream-record-#{System.unique_integer([:positive])}"
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:req_llm, :request, :start],
        fn _event, _measurements, metadata, _config ->
          send(owner, {:telemetry, metadata.provider, metadata.transport, metadata.mode})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  describe "Azure" do
    test "an OpenAI deployment streams over Finch to the deployment chat completions route" do
      model = azure_model("gpt-4o")

      opts = [
        api_key: "test-azure-key",
        deployment: "chat-deployment",
        base_url: "https://resource.openai.azure.com/openai"
      ]

      records = record(model, opts, "text/event-stream", openai_sse("over azure openai"))

      assert records.decisions == %{adapter: :http, plan: :finch, telemetry: {:azure, :finch}}
      assert_unsupported_diagnostic(records)
      assert records.finch_plan == nil
      assert records.path == "/openai/deployments/chat-deployment/chat/completions"
      assert records.query =~ "api-version="
      assert records.body["stream"] == true
      assert records.text == "over azure openai"
    end

    test "a Claude deployment streams over Finch to the Anthropic Messages route" do
      model = azure_model("claude-haiku-4-5")

      opts = [
        api_key: "test-azure-key",
        deployment: "claude-deployment",
        base_url: "https://resource.services.ai.azure.com/anthropic"
      ]

      records = record(model, opts, "text/event-stream", anthropic_sse("over azure claude"))

      assert records.decisions == %{adapter: :http, plan: :finch, telemetry: {:azure, :finch}}
      assert_unsupported_diagnostic(records)
      assert records.finch_plan == nil
      assert records.path == "/anthropic/v1/messages"
      assert records.body["stream"] == true
      assert records.text == "over azure claude"
    end
  end

  describe "Amazon Bedrock" do
    for use_converse <- [true, false] do
      @use_converse use_converse

      test "a catalog-only Claude model with use_converse=#{use_converse} streams over Finch while plan/3 rejects it" do
        model = ReqLLM.model!("amazon_bedrock:anthropic.claude-haiku-4-5-20251001-v1:0")
        assert model.catalog_only == true

        opts = [
          provider_options: [
            access_key_id: "AKIATEST",
            secret_access_key: "secretTEST",
            region: "us-east-1",
            use_converse: @use_converse
          ]
        ]

        chunks = Enum.map(bedrock_events(@use_converse), &encode_event(&1, @use_converse))
        records = record(model, opts, "application/vnd.amazon.eventstream", chunks)

        route = if @use_converse, do: "converse-stream", else: "invoke-with-response-stream"

        assert records.decisions == %{
                 adapter: :http,
                 plan: :finch,
                 telemetry: {:amazon_bedrock, :finch}
               }

        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: "the model is catalog-only"}} =
                 records.diagnostic

        assert_unsupported_diagnostic(%{
          diagnostic: ReqLLM.plan(%{model | catalog_only: false}, :chat, stream: true)
        })

        assert records.finch_plan == nil
        assert records.path == "/model/global.anthropic.claude-haiku-4-5-20251001-v1:0/#{route}"
        assert records.text == "over bedrock"
      end
    end
  end

  defp record(model, opts, content_type, chunks) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, owner: self(), content_type: content_type, chunks: chunks},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    redirect = fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end
    {:ok, provider} = ReqLLM.provider(model.provider)
    stream_opts = [stream: true, max_retries: 0, receive_timeout: 5_000] ++ opts

    {:ok, plan} = RequestPlan.from_stream(model, :chat, provider, stream_opts)

    assert {:ok, %StreamResponse{} = response} =
             ReqLLM.stream_text(
               model,
               "Hello",
               [on_finch_request: redirect, max_retries: 0, receive_timeout: 5_000] ++ opts
             )

    text = StreamResponse.text(response)
    assert_receive {:telemetry, telemetry_provider, telemetry_transport, :stream}
    assert_receive {:finch_request, "POST", finch_plan}
    assert_receive {:endpoint, path, query, body}

    %{
      decisions: %{
        adapter: Adapter.stream_transport(provider, model, stream_opts),
        plan: plan.transport,
        telemetry: {telemetry_provider, telemetry_transport}
      },
      diagnostic: ReqLLM.plan(model, :chat, stream: true),
      finch_plan: finch_plan,
      path: path,
      query: query,
      body: body,
      text: text
    }
  end

  defp assert_unsupported_diagnostic(records) do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} = records.diagnostic

    assert parameter ==
             "request plan is invalid; verify provider, operation, and transport metadata"
  end

  defp azure_model(id) do
    struct!(LLMDB.Model, id: id, provider: :azure, capabilities: %{chat: true})
  end

  defp openai_sse(text) do
    [
      ~s(data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":#{Jason.encode!(text)}}}]}\n\n),
      ~s(data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n),
      "data: [DONE]\n\n"
    ]
  end

  defp anthropic_sse(text) do
    Enum.map(anthropic_events(text), fn event ->
      "event: #{event["type"]}\ndata: #{Jason.encode!(event)}\n\n"
    end)
  end

  defp anthropic_events(text) do
    [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_1",
          "role" => "assistant",
          "content" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 0}
        }
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => text}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => 2}
      },
      %{"type" => "message_stop"}
    ]
  end

  defp bedrock_events(true) do
    [
      {"messageStart", %{"role" => "assistant"}},
      {"contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => "over bedrock"}}},
      {"contentBlockStop", %{"contentBlockIndex" => 0}},
      {"messageStop", %{"stopReason" => "end_turn"}},
      {"metadata", %{"usage" => %{"inputTokens" => 3, "outputTokens" => 2, "totalTokens" => 5}}}
    ]
  end

  defp bedrock_events(false), do: anthropic_events("over bedrock")

  defp encode_event(event, false) do
    encode_event({"chunk", %{"bytes" => event |> Jason.encode!() |> Base.encode64()}}, true)
  end

  defp encode_event({event_type, payload}, true) do
    headers =
      Enum.map_join(
        [
          {":message-type", "event"},
          {":event-type", event_type},
          {":content-type", "application/json"}
        ],
        fn {name, value} ->
          <<byte_size(name)::8, name::binary, 7::8, byte_size(value)::16, value::binary>>
        end
      )

    payload = Jason.encode!(payload)
    prelude = <<16 + byte_size(headers) + byte_size(payload)::32, byte_size(headers)::32>>
    message = <<prelude::binary, :erlang.crc32(prelude)::32, headers::binary, payload::binary>>
    <<message::binary, :erlang.crc32(message)::32>>
  end
end
