defmodule ReqLLM.RuntimePipelineTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import ReqLLM.Test.Helpers

  alias ReqLLM.Context
  alias ReqLLM.Error.API
  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Request, as: HTTPRequest
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input
  alias ReqLLM.Runtime
  alias ReqLLM.Test.FixturePath
  alias ReqLLM.Test.VCR
  alias ReqLLM.Usage.Pipeline

  @aws_opts [
    region: "us-east-1",
    access_key_id: "AKIATEST",
    secret_access_key: "test-secret-key",
    use_converse: false
  ]

  setup do
    previous_env = %{
      replay_root: System.get_env("REQ_LLM_FIXTURE_REPLAY_ROOT"),
      anthropic_key: System.get_env("ANTHROPIC_API_KEY"),
      google_key: System.get_env("GOOGLE_API_KEY"),
      openai_key: System.get_env("OPENAI_API_KEY"),
      aws_key: System.get_env("AWS_ACCESS_KEY_ID"),
      aws_secret: System.get_env("AWS_SECRET_ACCESS_KEY"),
      aws_region: System.get_env("AWS_REGION")
    }

    System.put_env("ANTHROPIC_API_KEY", "test-anthropic-key")
    System.put_env("GOOGLE_API_KEY", "test-google-key")
    System.put_env("OPENAI_API_KEY", "test-openai-key")
    System.put_env("AWS_ACCESS_KEY_ID", "AKIATEST")
    System.put_env("AWS_SECRET_ACCESS_KEY", "test-secret-key")
    System.put_env("AWS_REGION", "us-east-1")

    on_exit(fn ->
      restore_env("REQ_LLM_FIXTURE_REPLAY_ROOT", previous_env.replay_root)
      restore_env("ANTHROPIC_API_KEY", previous_env.anthropic_key)
      restore_env("GOOGLE_API_KEY", previous_env.google_key)
      restore_env("OPENAI_API_KEY", previous_env.openai_key)
      restore_env("AWS_ACCESS_KEY_ID", previous_env.aws_key)
      restore_env("AWS_SECRET_ACCESS_KEY", previous_env.aws_secret)
      restore_env("AWS_REGION", previous_env.aws_region)
    end)

    :ok
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp execute_provider(provider_mod, model, opts) do
    context = Context.new([Context.user("Hello")])
    input = %Input{operation: :chat, model: model, input: context, options: opts}
    {:ok, plan} = RequestPlan.from_input(input, provider_mod, :finch, operation_policy: false)
    Runtime.execute(plan, context, :infinity)
  end

  defp stub_name(prefix) do
    :"#{prefix}_#{System.unique_integer([:positive])}"
  end

  defp openai_success_body(usage \\ %{"prompt_tokens" => 10, "completion_tokens" => 5}) do
    %{
      "id" => "resp_1",
      "model" => "gpt-4-turbo",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "ok"},
          "finish_reason" => "stop"
        }
      ],
      "usage" => usage
    }
  end

  defp anthropic_success_body(model_id) do
    %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => model_id,
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
  end

  defp google_success_body(usage_metadata) do
    %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => "ok"}]},
          "finishReason" => "STOP"
        }
      ],
      "usageMetadata" => usage_metadata
    }
  end

  defp record_replay_transcript(path, canonical_json, opts \\ []) do
    VCR.record(path,
      provider: Keyword.get(opts, :provider, :openai),
      model: Keyword.get(opts, :model, "gpt-4-turbo"),
      request: %{
        method: "POST",
        url: Keyword.get(opts, :url, "https://api.openai.com/v1/chat/completions"),
        headers: [],
        canonical_json: canonical_json
      },
      response: %{status: 200, headers: [{"content-type", "application/json"}]},
      body: Jason.encode!(Keyword.get(opts, :response_body, openai_success_body()))
    )
  end

  defp vertex_url(project_id, model_action) do
    "https://aiplatform.googleapis.com/v1/projects/#{project_id}/locations/global/" <>
      "publishers/google/models/#{model_action}"
  end

  describe "Runtime + RetryPolicy + Telemetry across providers" do
    test "OpenAI, Anthropic, Google, and Bedrock share transient retries through Runtime" do
      cases = [
        {
          OpenAI,
          %LLMDB.Model{provider: :openai, id: "gpt-4-turbo"},
          [api_key: "test-openai-key"],
          openai_success_body()
        },
        {
          Anthropic,
          %LLMDB.Model{provider: :anthropic, id: "claude-3-5-haiku-20241022"},
          [api_key: "test-anthropic-key"],
          anthropic_success_body("claude-3-5-haiku-20241022")
        },
        {
          Google,
          %LLMDB.Model{provider: :google, id: "gemini-2.5-flash"},
          [api_key: "test-google-key"],
          google_success_body(%{"promptTokenCount" => 10, "candidatesTokenCount" => 5})
        },
        {
          AmazonBedrock,
          %LLMDB.Model{
            provider: :amazon_bedrock,
            id: "anthropic.claude-3-5-haiku-20241022-v1:0"
          },
          [provider_options: @aws_opts],
          anthropic_success_body("anthropic.claude-3-5-haiku-20241022-v1:0")
        }
      ]

      for {provider_mod, model, extra_opts, ok_body} <- cases do
        stub = stub_name(:provider_retry)
        {:ok, counter} = Agent.start_link(fn -> 0 end)

        HTTPTest.expect(stub, 2, fn _req ->
          case Agent.get_and_update(counter, &{&1, &1 + 1}) do
            0 -> HTTPTest.transport_error(:closed)
            _attempt -> HTTPTest.json(ok_body)
          end
        end)

        opts = Keyword.merge([http_options: [adapter: {HTTPTest, stub}]], extra_opts)
        assert {:ok, %ReqLLM.Response{} = response} = execute_provider(provider_mod, model, opts)
        assert ReqLLM.Response.text(response) == "ok"
        assert Agent.get(counter, & &1) == 2
        HTTPTest.verify!(stub)
      end
    end

    test "honors max_retries: 0 and custom retry_statuses via http_options" do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4-turbo"}

      stub_zero = stub_name(:zero_retries)
      {:ok, zero_counter} = Agent.start_link(fn -> 0 end)

      HTTPTest.expect(stub_zero, 1, fn _req ->
        Agent.update(zero_counter, &(&1 + 1))
        HTTPTest.transport_error(:closed)
      end)

      assert {:error, %API.Request{cause: %Mint.TransportError{reason: :closed}}} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 max_retries: 0,
                 http_options: [adapter: {HTTPTest, stub_zero}]
               )

      assert Agent.get(zero_counter, & &1) == 1
      HTTPTest.verify!(stub_zero)

      stub_unlisted = stub_name(:unlisted_status)
      {:ok, unlisted_counter} = Agent.start_link(fn -> 0 end)

      HTTPTest.expect(stub_unlisted, 1, fn _req ->
        Agent.update(unlisted_counter, &(&1 + 1))

        HTTPTest.json(
          503,
          %{"error" => %{"message" => "Overloaded"}},
          [{"retry-after", "0"}]
        )
      end)

      assert {:error, %API.Request{status: 503, reason: reason}} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 http_options: [
                   adapter: {HTTPTest, stub_unlisted},
                   max_retries: 2,
                   retry_statuses: [429, 529]
                 ]
               )

      assert reason =~ "Overloaded"

      assert Agent.get(unlisted_counter, & &1) == 1
      HTTPTest.verify!(stub_unlisted)

      stub_listed = stub_name(:listed_status)
      {:ok, listed_counter} = Agent.start_link(fn -> 0 end)

      HTTPTest.expect(stub_listed, 2, fn _req ->
        case Agent.get_and_update(listed_counter, &{&1, &1 + 1}) do
          0 -> HTTPTest.json(429, %{"error" => "limited"}, [{"retry-after", "0"}])
          _ -> HTTPTest.json(openai_success_body())
        end
      end)

      assert {:ok, %ReqLLM.Response{}} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 retry_statuses: [429, 529],
                 http_options: [adapter: {HTTPTest, stub_listed}, max_retries: 1]
               )

      assert Agent.get(listed_counter, & &1) == 2
      HTTPTest.verify!(stub_listed)
    end

    test "emits [:req_llm, :request, :retry] timing telemetry only while budget remains" do
      test_pid = self()
      handler_id = {__MODULE__, :retry_timing, System.unique_integer([:positive])}
      conversation_id = "runtime-retry-timing-#{System.unique_integer([:positive])}"
      model = %LLMDB.Model{provider: :openai, id: "gpt-4-turbo"}

      :ok =
        :telemetry.attach(
          handler_id,
          [:req_llm, :request, :retry],
          fn event, measurements, metadata, pid ->
            if get_in(metadata, [:request_options, :conversation_id]) == conversation_id do
              send(pid, {:retry_telemetry, event, measurements, metadata})
            end
          end,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      stub_retry = stub_name(:retry_telemetry)
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      HTTPTest.expect(stub_retry, 2, fn _req ->
        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 -> HTTPTest.transport_error(:closed)
          _ -> HTTPTest.json(openai_success_body())
        end
      end)

      assert {:ok, %ReqLLM.Response{}} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 max_retries: 1,
                 telemetry: [conversation_id: conversation_id],
                 http_options: [adapter: {HTTPTest, stub_retry}]
               )

      assert_receive {:retry_telemetry, [:req_llm, :request, :retry], measurements, metadata}
      assert measurements.duration >= 0
      assert metadata.retry.attempt == 1
      assert metadata.retry.next_attempt == 2
      assert metadata.retry.max_retries == 1
      assert metadata.retry.delay == 0
      assert metadata.retry.http_status == nil

      exhausted_conv = "runtime-retry-exhausted-#{System.unique_integer([:positive])}"
      exhausted_handler = {__MODULE__, :retry_exhausted, System.unique_integer([:positive])}

      :ok =
        :telemetry.attach(
          exhausted_handler,
          [:req_llm, :request, :retry],
          fn event, measurements, metadata, pid ->
            if get_in(metadata, [:request_options, :conversation_id]) == exhausted_conv do
              send(pid, {:exhausted_telemetry, event, measurements, metadata})
            end
          end,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(exhausted_handler) end)

      stub_exhausted = stub_name(:retry_exhausted)

      HTTPTest.expect(stub_exhausted, 1, fn _req ->
        HTTPTest.transport_error(:closed)
      end)

      assert {:error, %API.Request{cause: %Mint.TransportError{reason: :closed}}} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 max_retries: 0,
                 telemetry: [conversation_id: exhausted_conv],
                 http_options: [adapter: {HTTPTest, stub_exhausted}]
               )

      refute_received {:exhausted_telemetry, [:req_llm, :request, :retry], _, _}
    end
  end

  describe "Runtime + HTTPErrorMapping" do
    test "maps non-2xx error messages, status fallbacks, and provider error wrapping" do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4-turbo"}

      cases = [
        {400, ~s({"error":"Invalid request format"}), "Invalid request format"},
        {401, ~s({"error":{"message":"Invalid API key"}}), "Invalid API key"},
        {403, ~s({"message":"Quota exceeded"}), "Quota exceeded"},
        {404, ~s({"detail":"Endpoint not found"}), "Endpoint not found"},
        {429, ~s({"details":"Too many requests"}), "Too many requests"},
        {400, ~s({"error_description":"Malformed grant"}), "Malformed grant"},
        {401, ~s({"other":"field"}), "Unauthorized - Invalid or missing API key"},
        {400, ~s({"error":{"message":123}}),
         "Bad Request - Invalid parameters or malformed request"},
        {418, "I'm a teapot", "HTTP Error 418"},
        {502, "Bad Gateway", "Server Error - Internal API error"}
      ]

      for {status, raw_body, expected_reason} <- cases do
        stub = stub_name(:error_map)

        HTTPTest.expect(stub, 1, fn _req ->
          HTTPTest.binary(status, raw_body, "application/json", [{"X-Err", "1"}])
        end)

        req =
          HTTPRequest.new(
            method: :post,
            url: "https://api.example.test/v1/chat/completions",
            options: %{
              adapter: {HTTPTest, stub},
              max_retries: 0,
              json: %{"model" => "gpt-4-turbo"}
            }
          )

        assert {:error, %API.Request{} = error} = Runtime.execute_prepared(req, :infinity)
        assert error.status == status
        assert error.reason == expected_reason
        assert error.cause == nil
        assert {"x-err", "1"} in error.headers
        assert is_binary(error.request_body)
        HTTPTest.verify!(stub)
      end

      provider_stub = stub_name(:provider_error_map)

      HTTPTest.expect(provider_stub, 1, fn _req ->
        HTTPTest.json(401, %{"error" => %{"message" => "Invalid API key"}})
      end)

      assert {:error, %API.Request{} = wrapped} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 max_retries: 0,
                 http_options: [adapter: {HTTPTest, provider_stub}]
               )

      assert wrapped.status == 401
      assert %API.Response{status: 401} = wrapped.cause
      assert wrapped.reason =~ "Invalid API key"
      assert is_binary(wrapped.request_body)
      HTTPTest.verify!(provider_stub)

      request = HTTPRequest.new(body: ~s({"model":"test"}))
      response = HTTPResponse.new(status: 500, body: "")
      empty_err = HTTPErrorMapping.from_http_response(request, response)
      assert empty_err.reason == "Server Error - Internal API error"
      assert empty_err.request_body == ~s({"model":"test"})
    end

    test "wraps non-retryable transport exceptions with request_body and cause" do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4-turbo"}
      stub = stub_name(:nxdomain)

      HTTPTest.expect(stub, 1, fn _req ->
        HTTPTest.transport_error(:nxdomain)
      end)

      assert {:error, %API.Request{} = error} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 max_retries: 0,
                 http_options: [adapter: {HTTPTest, stub}]
               )

      assert error.status == nil
      assert error.response_body == nil
      assert is_binary(error.request_body)
      assert %Mint.TransportError{reason: :nxdomain} = error.cause
      assert error.reason == Exception.message(%Mint.TransportError{reason: :nxdomain})
      HTTPTest.verify!(stub)
    end
  end

  describe "Runtime + FixtureCapture buffered replay and validation" do
    test "attach_fixture stores model metadata and rejects path traversal names" do
      model = %LLMDB.Model{id: "gpt-4o", provider: :openai}
      request = HTTPRequest.new(url: "https://api.openai.com/v1/chat/completions")

      attached = FixtureCapture.attach_fixture(request, model, fixture: "basic")
      assert attached.private[:req_llm_model] == model
      assert attached.private[:fixture] == {:openai, "basic"}

      untouched = FixtureCapture.attach_fixture(request, model, [])
      refute Map.has_key?(untouched.private, :req_llm_model)
      refute Map.has_key?(untouched.private, :fixture)

      assert_raise ArgumentError, ~r/path separators/, fn ->
        FixtureCapture.attach_fixture(request, model, fixture: "../escape")
      end
    end

    @tag :tmp_dir
    test "replays matching fixtures through Runtime and rejects body mismatches", %{
      tmp_dir: tmp_dir
    } do
      System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", tmp_dir)
      model = %LLMDB.Model{id: "gpt-4-turbo", provider: :openai}
      path = FixturePath.file_under(tmp_dir, model, "basic")
      context = Context.new([Context.user("Hello")])

      {:ok, prepared_req} =
        OpenAI.prepare_request(:chat, model, context, api_key: "test-openai-key")

      record_replay_transcript(path, prepared_req.options[:json], model: "gpt-4-turbo")

      assert {:ok, %ReqLLM.Response{} = response} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 fixture: "basic"
               )

      assert ReqLLM.Response.text(response) == "ok"

      assert {:replay, %HTTPRequest{}, %HTTPResponse{status: 200, headers: headers}} =
               FixtureCapture.maybe_replay_buffered(prepared_req, model: model, fixture: "basic")

      assert headers == [{"content-type", "application/json"}]

      legacy_path = FixturePath.file_under(tmp_dir, model, "legacy")
      legacy_body = %{"messages" => [%{"content" => "Hello", "role" => "user"}]}
      record_replay_transcript(legacy_path, %{"canonical_json" => legacy_body})

      legacy_req =
        HTTPRequest.new(method: :post, url: "https://api.openai.com/v1/chat/completions")
        |> HTTPRequest.put_private(:llm_canonical_json, legacy_body)

      assert {:replay, %HTTPRequest{}, %HTTPResponse{status: 200}} =
               FixtureCapture.maybe_replay_buffered(legacy_req, model: model, fixture: "legacy")

      changed_req =
        HTTPRequest.new(method: :post, url: "https://api.openai.com/v1/chat/completions")
        |> HTTPRequest.put_private(:llm_canonical_json, %{
          "messages" => [%{"content" => "Changed", "role" => "user"}]
        })

      assert_raise RuntimeError,
                   ~r/Fixture request mismatch:.*canonical_json\.messages\[0\]\.content/s,
                   fn ->
                     FixtureCapture.maybe_replay_buffered(changed_req,
                       model: model,
                       fixture: "legacy"
                     )
                   end
    end

    @tag :tmp_dir
    test "Google and Vertex replay normalizes auth and project ID while rejecting diffs",
         %{tmp_dir: tmp_dir} do
      System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", tmp_dir)

      google_model = %LLMDB.Model{id: "gemini-2.5-flash", provider: :google}

      google_url =
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"

      for {recorded_query, current_query} <- [
            {"?key=legacy-secret", ""},
            {"?key=legacy-secret&alt=sse", "?alt=sse"},
            {"?alt=sse&key=legacy-secret", "?alt=sse"},
            {"", "?key=opt-out-secret"}
          ] do
        path = FixturePath.file_under(tmp_dir, google_model, "google_auth")
        record_replay_transcript(path, %{}, provider: :google, url: google_url <> recorded_query)

        req =
          HTTPRequest.new(
            method: :post,
            url: google_url <> current_query,
            headers: [{"x-goog-api-key", "header-secret"}]
          )
          |> HTTPRequest.put_private(:llm_canonical_json, %{})

        assert {:replay, %HTTPRequest{}, %HTTPResponse{status: 200}} =
                 FixtureCapture.maybe_replay_buffered(req,
                   model: google_model,
                   fixture: "google_auth"
                 )
      end

      google_diff_path = FixturePath.file_under(tmp_dir, google_model, "google_diff")

      record_replay_transcript(google_diff_path, %{},
        provider: :google,
        url: google_url <> "?key=legacy-secret&alt=sse"
      )

      for {method, current_url, body} <- [
            {:get, google_url <> "?alt=sse", %{}},
            {:post, google_url <> "?alt=json", %{}},
            {:post, google_url <> "?alt=sse", %{"contents" => []}},
            {:post, google_url <> "Changed?alt=sse", %{}}
          ] do
        req =
          HTTPRequest.new(method: method, url: current_url)
          |> HTTPRequest.put_private(:llm_canonical_json, body)

        assert_raise RuntimeError, ~r/Fixture request mismatch/, fn ->
          FixtureCapture.maybe_replay_buffered(req, model: google_model, fixture: "google_diff")
        end
      end

      vertex_model = %LLMDB.Model{id: "gemini-2.5-flash", provider: :google_vertex}
      vertex_path = FixturePath.file_under(tmp_dir, vertex_model, "vertex_project")

      record_replay_transcript(vertex_path, %{},
        provider: :google_vertex,
        url: vertex_url("recording-project", "gemini-2.5-flash:generateContent")
      )

      vertex_ok =
        HTTPRequest.new(
          method: :post,
          url: vertex_url("replay-project", "gemini-2.5-flash:generateContent")
        )
        |> HTTPRequest.put_private(:llm_canonical_json, %{})

      assert {:replay, %HTTPRequest{}, %HTTPResponse{status: 200}} =
               FixtureCapture.maybe_replay_buffered(vertex_ok,
                 model: vertex_model,
                 fixture: "vertex_project"
               )

      for bad_url <- [
            vertex_url("replay-project", "gemini-2.5-pro:generateContent"),
            String.replace(
              vertex_url("replay-project", "gemini-2.5-flash:generateContent"),
              "/locations/global/",
              "/locations/us-central1/"
            )
          ] do
        bad_req =
          HTTPRequest.new(method: :post, url: bad_url)
          |> HTTPRequest.put_private(:llm_canonical_json, %{})

        assert_raise RuntimeError, ~r/Fixture request mismatch:.*Field: \$\.url/s, fn ->
          FixtureCapture.maybe_replay_buffered(bad_req,
            model: vertex_model,
            fixture: "vertex_project"
          )
        end
      end

      openai_model = %LLMDB.Model{id: "gpt-4o", provider: :openai}
      openai_path = FixturePath.file_under(tmp_dir, openai_model, "non_google_auth")

      record_replay_transcript(openai_path, %{},
        provider: :openai,
        url: "https://api.openai.com/v1/chat/completions?key=secret"
      )

      openai_req =
        HTTPRequest.new(method: :post, url: "https://api.openai.com/v1/chat/completions")
        |> HTTPRequest.put_private(:llm_canonical_json, %{})

      assert_raise RuntimeError, ~r/Fixture request mismatch:.*Field: \$\.url/s, fn ->
        FixtureCapture.maybe_replay_buffered(openai_req,
          model: openai_model,
          fixture: "non_google_auth"
        )
      end
    end
  end

  describe "Runtime + Usage.Pipeline cost calculation and telemetry" do
    test "calculates 6-decimal costs, emits [:req_llm, :token_usage], and runs post_decode" do
      test_pid = self()
      handler_id = {__MODULE__, :token_usage, System.unique_integer([:positive])}

      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4-usage-runtime-#{System.unique_integer([:positive])}",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      :ok =
        :telemetry.attach(
          handler_id,
          [:req_llm, :token_usage],
          fn _event, measurements, metadata, pid ->
            if metadata.model.provider == model.provider and metadata.model.id == model.id do
              send(pid, {:token_usage, measurements, metadata})
            end
          end,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      stub = stub_name(:usage_cost)

      HTTPTest.expect(stub, 1, fn _req ->
        HTTPTest.json(openai_success_body(%{"prompt_tokens" => 100, "completion_tokens" => 50}))
      end)

      post_decode_hook = fn %ReqLLM.Response{} = resp ->
        {:ok, %{resp | provider_meta: Map.put(resp.provider_meta, :post_decoded, true)}}
      end

      assert {:ok, %ReqLLM.Response{} = response} =
               execute_provider(OpenAI, model,
                 api_key: "test-openai-key",
                 http_options: [adapter: {HTTPTest, stub}, post_decode: post_decode_hook]
               )

      assert response.provider_meta[:post_decoded] == true
      assert response.usage.input_tokens == 100
      assert response.usage.output_tokens == 50
      assert response.usage.total_cost == 0.000003

      assert_receive {:token_usage, measurements, metadata}
      assert measurements.cost == 0.000003
      assert metadata.model.provider == model.provider
      assert metadata.model.id == model.id
      assert metadata.mode == :sync
      assert metadata.transport == :finch
      HTTPTest.verify!(stub)
    end

    test "applies Gemini reasoning token costing while leaving OpenAI reasoning unbilled twice" do
      google_model = %LLMDB.Model{
        provider: :google,
        id: "gemini-2.5-flash-runtime-#{System.unique_integer([:positive])}",
        pricing: pricing_from_cost(%{input: 0.30, output: 2.50})
      }

      google_stub = stub_name(:google_reasoning)

      HTTPTest.expect(google_stub, 1, fn _req ->
        HTTPTest.json(
          google_success_body(%{
            "promptTokenCount" => 1000,
            "candidatesTokenCount" => 500,
            "thoughtsTokenCount" => 200
          })
        )
      end)

      assert {:ok, %ReqLLM.Response{} = google_resp} =
               execute_provider(Google, google_model,
                 api_key: "test-google-key",
                 http_options: [adapter: {HTTPTest, google_stub}]
               )

      expected_in = Float.round(1000 * 0.30 / 1_000_000, 6)
      expected_out = Float.round(700 * 2.50 / 1_000_000, 6)
      assert google_resp.usage.input_tokens == 1000
      assert google_resp.usage.output_tokens == 700
      assert google_resp.usage.reasoning_tokens == 200
      assert google_resp.usage.input_cost == expected_in
      assert google_resp.usage.output_cost == expected_out
      HTTPTest.verify!(google_stub)

      openai_model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4-reasoning-runtime-#{System.unique_integer([:positive])}",
        pricing: pricing_from_cost(%{input: 2.50, output: 10.0})
      }

      openai_stub = stub_name(:openai_reasoning)

      HTTPTest.expect(openai_stub, 1, fn _req ->
        HTTPTest.json(
          openai_success_body(%{
            "prompt_tokens" => 1000,
            "completion_tokens" => 700,
            "completion_tokens_details" => %{"reasoning_tokens" => 200}
          })
        )
      end)

      assert {:ok, %ReqLLM.Response{} = openai_resp} =
               execute_provider(OpenAI, openai_model,
                 api_key: "test-openai-key",
                 http_options: [adapter: {HTTPTest, openai_stub}]
               )

      assert openai_resp.usage.input_tokens == 1000
      assert openai_resp.usage.output_tokens == 700
      assert openai_resp.usage.reasoning_tokens == 200
      assert openai_resp.usage.input_cost == Float.round(1000 * 2.50 / 1_000_000, 6)
      assert openai_resp.usage.output_cost == Float.round(700 * 10.0 / 1_000_000, 6)
      HTTPTest.verify!(openai_stub)
    end

    test "handles unpriced models without crashing and keeps telemetry logs quiet" do
      unpriced_model = %LLMDB.Model{provider: :openai, id: "gpt-unpriced", pricing: nil}
      stub = stub_name(:unpriced)

      HTTPTest.expect(stub, 1, fn _req ->
        HTTPTest.json(openai_success_body(%{"prompt_tokens" => 50, "completion_tokens" => 25}))
      end)

      {result, _log} =
        with_log(fn ->
          execute_provider(OpenAI, unpriced_model,
            api_key: "test-openai-key",
            http_options: [adapter: {HTTPTest, stub}]
          )
        end)

      assert {:ok, %ReqLLM.Response{} = response} = result
      assert response.usage.input_tokens == 50
      assert response.usage.output_tokens == 25
      refute Map.has_key?(response.usage, :total_cost)

      assert {:ok, extracted} =
               Pipeline.extract(
                 %{
                   "usage" => %{
                     "prompt_tokens" => 10,
                     "completion_tokens" => 5,
                     "prompt_tokens_details" => %{"cached_tokens" => 50}
                   }
                 },
                 unpriced_model,
                 :chat
               )

      assert extracted.cached_input <= extracted.input
      HTTPTest.verify!(stub)
    end
  end
end
