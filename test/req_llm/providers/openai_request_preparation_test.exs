defmodule ReqLLM.Providers.OpenAIRequestPreparationTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenAI, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.OpenAI

  describe "request preparation & pipeline wiring" do
    test "prepare_request merges custom Finch options with the request timeout" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          receive_timeout: 45_000,
          req_http_options: [finch: [name: :custom_finch, pool_tag: :bulk]]
        )

      assert request.options[:finch][:name] == :custom_finch
      assert request.options[:finch][:pool_tag] == :bulk
      assert request.options[:finch][:pool_timeout] == 45_000
    end

    test "prepare_request honors caller retry limits in chat and object pipelines" do
      {:ok, chat_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      {:ok, object_model} = ReqLLM.model("openai:gpt-4o-mini")
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, chat_request} =
        OpenAI.prepare_request(:chat, chat_model, "Hello", max_retries: 0)

      {:ok, object_request} =
        OpenAI.prepare_request(:object, object_model, "Hello",
          compiled_schema: schema,
          max_retries: 1
        )

      {:ok, default_request} = OpenAI.prepare_request(:chat, chat_model, "Hello", [])

      assert chat_request.options[:max_retries] == 0
      assert object_request.options[:max_retries] == 1
      assert default_request.options[:max_retries] == 3

      cases = [
        {:chat, chat_model, [], 0, 1},
        {:object, object_model, [compiled_schema: schema], 1, 2}
      ]

      Enum.each(cases, fn {operation, model, extra_opts, max_retries, expected_attempts} ->
        parent = self()

        adapter = fn request ->
          send(parent, {:attempt, operation})
          {request, %Req.TransportError{reason: :closed}}
        end

        opts =
          [max_retries: max_retries, req_http_options: ReqLLM.Test.HTTPAdapter.options(adapter)] ++
            extra_opts

        {:ok, request} = OpenAI.prepare_request(operation, model, "Hello", opts)
        assert {:error, _reason} = Req.request(request)

        Enum.each(1..expected_attempts, fn _attempt ->
          assert_receive {:attempt, ^operation}
        end)

        refute_received {:attempt, ^operation}
      end)
    end

    test "prepare_request routes gpt-4o models to Responses API" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Req.Request{} = request
      assert request.url.path == "/responses"
      assert request.method == :post
    end

    test "prepare_request routes gpt-4.1 models to Responses API" do
      {:ok, model} = ReqLLM.model("openai:gpt-4.1-mini")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Req.Request{} = request
      assert request.url.path == "/responses"
      assert request.method == :post
    end

    test "prepare_request routes codex models to Responses API" do
      {:ok, model} = ReqLLM.model("openai:gpt-5.3-codex")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Req.Request{} = request
      assert request.url.path == "/responses"
      assert request.method == :post
    end

    test "prepare_request uses json transcription format for gpt-4o transcribe variants" do
      model_ids = [
        "gpt-4o-transcribe",
        "gpt-4o-transcribe-diarize",
        "gpt-4o-mini-transcribe",
        "gpt-4o-mini-transcribe-2025-03-20",
        "gpt-4o-mini-transcribe-2025-12-15"
      ]

      for model_id <- model_ids do
        {:ok, model} = ReqLLM.model("openai:#{model_id}")
        {:ok, request} = OpenAI.prepare_request(:transcription, model, "audio", [])

        assert Keyword.get(request.options[:form_multipart], :response_format) == "json"
      end
    end

    test "prepare_request preserves verbose transcription format for whisper" do
      {:ok, model} = ReqLLM.model("openai:whisper-1")

      {:ok, request} = OpenAI.prepare_request(:transcription, model, "audio", [])

      assert Keyword.get(request.options[:form_multipart], :response_format) == "verbose_json"
    end

    test "prepare_request defaults audio output fields for gpt-audio chat models" do
      {:ok, model} = ReqLLM.model("openai:gpt-audio-mini")

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "Reply with exactly: pong", api_key: "test-key")

      encoded_request = ReqLLM.Providers.OpenAI.ChatAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      assert body["modalities"] == ["text", "audio"]
      assert body["audio"] == %{"format" => "mp3", "voice" => "alloy"}
    end

    test "prepare_request passes through top-level reasoning_effort option to Chat Completions API request body" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "How are you?",
          api_key: "test-key",
          reasoning_effort: :high
        )

      encoded_request = ReqLLM.Providers.OpenAI.ChatAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      assert body["reasoning_effort"] == "high"
    end

    test "prepare_request passes through top-level reasoning_summary option to Responses API request body" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "Is 143 prime?",
          api_key: "test-key",
          reasoning_effort: :high,
          reasoning_summary: "auto"
        )

      encoded_request = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      assert body["reasoning"] == %{"effort" => "high", "summary" => "auto"}
    end

    test "prepare_request builds a compaction request for Responses API models" do
      {:ok, model} = ReqLLM.model("openai:gpt-5.4")
      context = Context.new([Context.user("Draft a landing page.")])

      {:ok, request} =
        OpenAI.prepare_request(:compact, model, context,
          api_key: "test-key",
          provider_options: [previous_response_id: "resp_1"]
        )

      assert request.url.path == "/responses/compact"
      assert request.options[:operation] == :compact
      assert request.options[:api_mod] == ReqLLM.Providers.OpenAI.ResponsesAPI
      assert is_binary(request.options[:base_url])

      body =
        request
        |> ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert body == %{"model" => "gpt-5.4", "previous_response_id" => "resp_1"}
    end

    test "prepare_request rejects compaction for Chat Completions models" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "chat-test-model",
        capabilities: %{chat: true},
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               OpenAI.prepare_request(:compact, model, "Hello", api_key: "test-key")

      assert message =~ "Responses API model"
    end

    test "attach_stream defaults chat max_tokens from model output limit" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "chat-test-model",
        limits: %{output: 4096},
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      context = context_fixture()

      {:ok, request} = OpenAI.attach_stream(model, context, [api_key: "test-key"], nil)

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["max_tokens"] == model.limits.output
    end

    test "attach_stream preserves explicit chat max_tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "chat-test-model",
        limits: %{output: 4096},
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      context = context_fixture()

      {:ok, request} =
        OpenAI.attach_stream(model, context, [api_key: "test-key", max_tokens: 123], nil)

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["max_tokens"] == 123
    end

    test "attach_stream defaults responses max_output_tokens from model output limit" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} = OpenAI.attach_stream(model, context, [api_key: "test-key"], nil)

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["max_output_tokens"] == model.limits.output
    end

    test "attach_stream preserves explicit responses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} =
        OpenAI.attach_stream(
          model,
          context,
          [api_key: "test-key", max_completion_tokens: 456],
          nil
        )

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["max_output_tokens"] == 456
    end

    test "attach_stream preserves explicit responses max_output_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} =
        OpenAI.attach_stream(model, context, [api_key: "test-key", max_output_tokens: 789], nil)

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["max_output_tokens"] == 789
    end

    test "attach_stream accepts translated reasoning effort strings" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")
      context = context_fixture()

      {:ok, request} =
        OpenAI.attach_stream(model, context, [api_key: "test-key", reasoning_effort: "low"], nil)

      body = ReqLLM.Test.Helpers.json_body(request)
      assert body["reasoning"] == %{"effort" => "low"}
    end

    test "attach_stream omits authorization for explicit anonymous auth" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "anonymous-chat-model",
        base_url: "http://localhost:8000/v1",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      opts = [
        auth_mode: "none",
        api_key: "synthetic-configured-api-key",
        oauth_file: "/missing/synthetic-oauth.json"
      ]

      {:ok, request} = OpenAI.attach_stream(model, context_fixture(), opts, nil)

      refute Enum.any?(request.headers, fn {name, _value} ->
               String.downcase(name) == "authorization"
             end)
    end

    test "streaming requests preserve an explicit provider wire model ID" do
      for protocol <- ["openai_chat", "openai_responses"] do
        model = %LLMDB.Model{
          provider: :openai,
          id: "catalog-model",
          provider_model_id: "exact-wire-model",
          base_url: "http://localhost:8000/v1",
          extra: %{wire: %{protocol: protocol}}
        }

        {:ok, request} = OpenAI.attach_stream(model, context_fixture(), [auth_mode: :none], nil)
        assert ReqLLM.Test.Helpers.json_body(request)["model"] == "exact-wire-model"
      end

      model = %LLMDB.Model{
        provider: :openai,
        id: "catalog-model",
        provider_model_id: "exact-wire-model",
        base_url: "http://localhost:8000/v1",
        extra: %{wire: %{protocol: "openai_responses"}}
      }

      {:ok, request} =
        ReqLLM.Providers.OpenAI.ResponsesAPI.attach_websocket_stream(
          model,
          context_fixture(),
          auth_mode: :none
        )

      assert [event] = request.initial_messages
      assert Jason.decode!(event)["model"] == "exact-wire-model"
    end

    test "anonymous requests reject preconfigured authentication rather than transmitting it" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "anonymous-chat-model",
        base_url: "http://localhost:8000/v1",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      for request <- [
            Req.new(auth: {:bearer, "synthetic-must-not-leak"}),
            Req.new(headers: [{"Authorization", "Bearer synthetic-must-not-leak"}])
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          OpenAI.attach(request, model, auth_mode: :none)
        end
      end

      for opts <- [
            [auth_mode: :none, auth: {:bearer, "synthetic-must-not-leak"}],
            [auth_mode: :none, headers: [{"Authorization", "Bearer synthetic-must-not-leak"}]]
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          OpenAI.attach(Req.new(), model, opts)
        end
      end

      assert {:error, error} =
               OpenAI.attach_stream(
                 model,
                 context_fixture(),
                 [
                   auth_mode: :none,
                   req_http_options: [
                     headers: [{"Authorization", "Bearer synthetic-must-not-leak"}]
                   ]
                 ],
                 nil
               )

      refute Exception.message(error) =~ "synthetic-must-not-leak"
    end

    test "prepare_request for :object defaults token limit from model output limit" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, request} = OpenAI.prepare_request(:object, model, context, compiled_schema: schema)

      body = request |> OpenAI.encode_body() |> ReqLLM.Test.Helpers.json_body()

      token_limit =
        body["max_tokens"] || body["max_completion_tokens"] || body["max_output_tokens"]

      assert token_limit == model.limits.output
    end

    test "prepare_request honors explicit string-key openai_chat wire protocol" do
      {:ok, model} =
        ReqLLM.model(%{
          provider: :openai,
          id: "gpt-5.3-codex",
          extra: %{"wire" => %{"protocol" => "openai_chat"}}
        })

      context = context_fixture()
      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Req.Request{} = request
      assert request.url.path == "/chat/completions"
      assert request.method == :post
    end

    test "prepare_request creates configured embedding request" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"
      opts = [provider_options: [dimensions: 512]]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)

      assert %Req.Request{} = request
      assert request.url.path == "/embeddings"
      assert request.method == :post
    end

    test "prepare_request configures authentication and pipeline for chat" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      prompt = "Hello, world!"
      opts = [api_key: "test-key-12345", temperature: 0.5, max_tokens: 50]

      {:ok, request} = OpenAI.prepare_request(:chat, model, prompt, opts)

      # Verify core options
      assert request.options[:model] == model.model
      assert request.options[:temperature] == 0.5
      assert request.options[:max_tokens] == 50
      assert request.headers["authorization"] == ["Bearer test-key-12345"]

      # Verify pipeline steps
      request_steps = Keyword.keys(request.request_steps)
      response_steps = Keyword.keys(request.response_steps)

      assert :llm_encode_body in request_steps
      assert :llm_decode_response in response_steps
    end

    test "prepare_request configures authentication and pipeline for embedding" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"
      opts = [api_key: "test-key-12345", provider_options: [dimensions: 512]]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)

      # Verify embedding-specific options
      assert request.options[:model] == model.model
      assert request.options[:operation] == :embedding
      assert request.options[:text] == "Hello, world!"
      assert request.options[:provider_options][:dimensions] == 512

      # Verify authentication
      assert request.headers["authorization"] == ["Bearer test-key-12345"]
    end

    test "prepare_request supports oauth access_token auth" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      oauth_token = "oauth-openai-token-123"

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "Hello",
          provider_options: [auth_mode: :oauth, access_token: oauth_token]
        )

      assert request.headers["authorization"] == ["Bearer #{oauth_token}"]
    end

    test "prepare_request omits authorization for explicit anonymous auth" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "anonymous-chat-model",
        base_url: "http://localhost:8000/v1",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      opts = [
        auth_mode: :none,
        api_key: "synthetic-configured-api-key",
        oauth_file: "/missing/synthetic-oauth.json"
      ]

      {:ok, request} = OpenAI.prepare_request(:chat, model, "Hello", opts)

      refute Map.has_key?(request.headers, "authorization")
      refute request.options[:auth]
    end

    test "anonymous speech omits credentials on the public request path" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.request_path == "/v1/audio/speech"
        assert Plug.Conn.get_req_header(conn, "authorization") == []

        conn
        |> Plug.Conn.put_resp_content_type("audio/mpeg")
        |> Plug.Conn.send_resp(200, "synthetic-audio")
      end)

      for mode <- [:none, "none"],
          auth_opts <- [[auth_mode: mode], [provider_options: [auth_mode: mode]]],
          api_key <- ["synthetic-configured-api-key", ""] do
        opts =
          auth_opts ++
            [
              api_key: api_key,
              oauth_file: "/missing/synthetic-oauth.json",
              base_url: "http://example.invalid/v1",
              req_http_options: [plug: {Req.Test, __MODULE__}]
            ]

        assert {:ok, %ReqLLM.Speech.Result{audio: "synthetic-audio"}} =
                 ReqLLM.speak(model, "Hello", opts)
      end
    end

    test "anonymous speech rejects contradictory HTTP authentication" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      for http_opts <- [
            [auth: {:bearer, "synthetic-must-not-leak"}],
            [headers: [{"Authorization", "Bearer synthetic-must-not-leak"}]]
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, ~r/Anonymous authentication/, fn ->
          OpenAI.prepare_request(:speech, model, "Hello",
            auth_mode: :none,
            req_http_options: http_opts
          )
        end
      end
    end

    test "speech keeps bearer authentication by default" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      Req.Test.stub(__MODULE__, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer synthetic-api-key"]

        conn
        |> Plug.Conn.put_resp_content_type("audio/mpeg")
        |> Plug.Conn.send_resp(200, "synthetic-audio")
      end)

      assert {:ok, %ReqLLM.Speech.Result{audio: "synthetic-audio"}} =
               ReqLLM.speak(model, "Hello",
                 api_key: "synthetic-api-key",
                 base_url: "http://example.invalid/v1",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )
    end

    test "prepare_request supports oauth credentials loaded from file" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      tmp_dir =
        Path.join(System.tmp_dir!(), "req_llm_openai_oauth_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      path = Path.join(tmp_dir, "oauth.json")

      on_exit(fn -> File.rm_rf(tmp_dir) end)

      File.write!(
        path,
        Jason.encode_to_iodata!(
          %{
            "openai-codex" => %{
              "type" => "oauth",
              "access" => "oauth-file-token-123",
              "refresh" => "oauth-file-refresh-123",
              "expires" => System.system_time(:millisecond) + 60_000
            }
          },
          pretty: true
        )
      )

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "Hello",
          provider_options: [auth_mode: :oauth, oauth_file: path]
        )

      assert request.headers["authorization"] == ["Bearer oauth-file-token-123"]
    end

    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      # Unsupported operation
      {:error, error} = OpenAI.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      # Provider mismatch
      {:ok, wrong_model} = ReqLLM.model("groq:llama-3.1-8b-instant")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        Req.new() |> OpenAI.attach(wrong_model, [])
      end
    end

    test "prepare_request uses longer timeout for reasoning models (Responses API)" do
      {:ok, chat_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      {:ok, reasoning_model} = ReqLLM.model("openai:gpt-5")
      context = context_fixture()

      {:ok, chat_request} = OpenAI.prepare_request(:chat, chat_model, context, [])
      {:ok, reasoning_request} = OpenAI.prepare_request(:chat, reasoning_model, context, [])

      chat_timeout = chat_request.options[:receive_timeout]
      reasoning_timeout = reasoning_request.options[:receive_timeout]

      assert reasoning_timeout >= chat_timeout
      assert reasoning_timeout >= 300_000
    end

    test "prepare_request respects user-specified receive_timeout" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, receive_timeout: 60_000)

      assert request.options[:receive_timeout] == 60_000
    end
  end
end
