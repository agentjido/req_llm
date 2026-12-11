defmodule ReqLLM.Providers.OpenAITest do
  @moduledoc """
  Provider-level tests for OpenAI implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> attach -> request -> decode pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenAI, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.OpenAI

  describe "request preparation & pipeline wiring" do
    test "prepare_request merges custom Finch options with the request timeout" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          receive_timeout: 45_000,
          http_options: [finch: [name: :custom_finch, pool_tag: :bulk]]
        )

      assert request.options[:finch][:name] == :custom_finch
      assert request.options[:finch][:pool_tag] == :bulk
      assert request.options[:receive_timeout] == 45_000

      {finch_name, finch_opts, _build_opts} = Pool.resolve_finch_options(request.options)
      assert finch_name == :custom_finch
      assert finch_opts[:receive_timeout] == 45_000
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

        adapter = fn _request ->
          send(parent, {:attempt, operation})
          HTTPTest.transport_error(:closed)
        end

        opts =
          [
            max_retries: max_retries,
            http_options: [adapter: adapter, retry_delay: 0]
          ] ++ extra_opts

        {:ok, request} = OpenAI.prepare_request(operation, model, "Hello", opts)
        assert {:error, _reason} = Client.request(request)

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

      assert %Request{} = request
      assert request.url == "/responses"
      assert request.method == :post
    end

    test "prepare_request routes gpt-4.1 models to Responses API" do
      {:ok, model} = ReqLLM.model("openai:gpt-4.1-mini")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Request{} = request
      assert request.url == "/responses"
      assert request.method == :post
    end

    test "prepare_request routes codex models to Responses API" do
      {:ok, model} = ReqLLM.model("openai:gpt-5.3-codex")
      context = context_fixture()

      {:ok, request} = OpenAI.prepare_request(:chat, model, context, [])

      assert %Request{} = request
      assert request.url == "/responses"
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

      body = decoded_request_body(request)

      assert body["modalities"] == ["text", "audio"]
      assert body["audio"] == %{"format" => "mp3", "voice" => "alloy"}
    end

    test "prepare_request passes through top-level reasoning_effort option to Chat Completions API request body" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "How are you?",
          api_key: "test-key",
          reasoning_effort: :high
        )

      body = decoded_request_body(request)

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

      body = decoded_request_body(request)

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

      assert request.url == "/responses/compact"
      assert request.options[:operation] == :compact
      assert request.options[:api_mod] == ReqLLM.Providers.OpenAI.ResponsesAPI
      assert is_binary(request.base_url)

      body = decoded_request_body(request)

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

    test "streaming prepare_request defaults chat max_tokens from model output limit" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "chat-test-model",
        limits: %{output: 4096},
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context, api_key: "test-key", stream: true)

      body = decoded_request_body(request)
      assert body["max_tokens"] == model.limits.output
    end

    test "streaming prepare_request preserves explicit chat max_tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "chat-test-model",
        limits: %{output: 4096},
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          api_key: "test-key",
          max_tokens: 123,
          stream: true
        )

      body = decoded_request_body(request)
      assert body["max_tokens"] == 123
    end

    test "streaming prepare_request defaults responses max_output_tokens from model output limit" do
      model = ReqLLM.Test.ModelFixtures.openai_4o("gpt-4o")
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context, api_key: "test-key", stream: true)

      body = decoded_request_body(request)
      assert body["max_output_tokens"] == model.limits.output
    end

    test "streaming prepare_request preserves explicit responses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          api_key: "test-key",
          max_completion_tokens: 456,
          stream: true
        )

      body = decoded_request_body(request)
      assert body["max_output_tokens"] == 456
    end

    test "streaming prepare_request preserves explicit responses max_output_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          api_key: "test-key",
          max_output_tokens: 789,
          stream: true
        )

      body = decoded_request_body(request)
      assert body["max_output_tokens"] == 789
    end

    test "streaming prepare_request accepts translated reasoning effort strings" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")
      context = context_fixture()

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, context,
          api_key: "test-key",
          reasoning_effort: "low",
          stream: true
        )

      body = decoded_request_body(request)
      assert body["reasoning"] == %{"effort" => "low"}
    end

    test "streaming prepare_request omits authorization for explicit anonymous auth" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "anonymous-chat-model",
        base_url: "http://localhost:8000/v1",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      opts = [
        auth_mode: "none",
        api_key: "synthetic-configured-api-key",
        oauth_file: "/missing/synthetic-oauth.json",
        stream: true
      ]

      {:ok, request} = OpenAI.prepare_request(:chat, model, context_fixture(), opts)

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

        {:ok, request} =
          OpenAI.prepare_request(:chat, model, context_fixture(), auth_mode: :none, stream: true)

        assert decoded_request_body(request)["model"] == "exact-wire-model"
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

      for http_opts <- [
            [auth: {:bearer, "synthetic-must-not-leak"}],
            [headers: [{"Authorization", "Bearer synthetic-must-not-leak"}]]
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          OpenAI.prepare_request(:chat, model, context_fixture(),
            auth_mode: :none,
            http_options: http_opts
          )
        end
      end

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          OpenAI.prepare_request(:chat, model, context_fixture(),
            auth_mode: :none,
            stream: true,
            http_options: [
              headers: [{"Authorization", "Bearer synthetic-must-not-leak"}]
            ]
          )
        end

      refute Exception.message(error) =~ "synthetic-must-not-leak"
    end

    test "prepare_request for :object defaults token limit from model output limit" do
      model = ReqLLM.Test.ModelFixtures.openai_4o("gpt-4o-mini")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, request} = OpenAI.prepare_request(:object, model, context, compiled_schema: schema)

      body = decoded_request_body(request)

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

      assert %Request{} = request
      assert request.url == "/chat/completions"
      assert request.method == :post
    end

    test "prepare_request creates configured embedding request" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"
      opts = [provider_options: [dimensions: 512]]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)

      assert %Request{} = request
      assert request.url == "/embeddings"
      assert request.method == :post
    end

    test "prepare_request configures authentication and pipeline for chat" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4-turbo"})
      prompt = "Hello, world!"
      opts = [api_key: "test-key-12345", temperature: 0.5, max_tokens: 50]

      {:ok, request} = OpenAI.prepare_request(:chat, model, prompt, opts)
      body = decoded_request_body(request)

      assert body["model"] == model.model
      assert body["temperature"] == 0.5
      assert body["max_tokens"] == 50
      assert request_header(request, "authorization") == "Bearer test-key-12345"
      assert request.private[:provider_mod] == OpenAI
    end

    test "prepare_request configures authentication and pipeline for embedding" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"
      opts = [api_key: "test-key-12345", provider_options: [dimensions: 512]]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)
      body = decoded_request_body(request)

      assert body["model"] == model.model
      assert request.private[:operation] == :embedding
      assert body["input"] == "Hello, world!"
      assert body["dimensions"] == 512
      assert request_header(request, "authorization") == "Bearer test-key-12345"
    end

    test "prepare_request supports oauth access_token auth" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      oauth_token = "oauth-openai-token-123"

      {:ok, request} =
        OpenAI.prepare_request(:chat, model, "Hello",
          provider_options: [auth_mode: :oauth, access_token: oauth_token]
        )

      assert request_header(request, "authorization") == "Bearer #{oauth_token}"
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

      assert request_header(request, "authorization") == nil
      refute request.options[:auth]
    end

    test "anonymous speech omits credentials on the public request path" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      HTTPTest.stub(__MODULE__, fn req ->
        assert Request.build_uri(req).path == "/v1/audio/speech"
        assert Request.get_header(req, "authorization") == nil
        HTTPTest.binary("synthetic-audio", "audio/mpeg")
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
              http_options: [adapter: {HTTPTest, __MODULE__}]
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
            http_options: http_opts
          )
        end
      end
    end

    test "anonymous speech and Files reject contradictory http_options credentials" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      HTTPTest.stub(__MODULE__, fn _req ->
        flunk("Anonymous requests must reject contradictory credentials before HTTP dispatch")
      end)

      for http_auth <- [
            [auth: {:bearer, "synthetic-inherited-credential"}],
            [headers: [{"Authorization", "Bearer synthetic-inherited-credential"}]]
          ] do
        opts = [
          auth_mode: :none,
          api_key: "synthetic-configured-api-key",
          base_url: "http://example.invalid/v1",
          http_options: [{:adapter, {HTTPTest, __MODULE__}} | http_auth]
        ]

        assert_raise ReqLLM.Error.Invalid.Parameter, ~r/Anonymous authentication/, fn ->
          ReqLLM.speak(model, "Hello", opts)
        end

        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                 ReqLLM.Providers.OpenAI.Files.list(opts)

        assert Exception.message(error) =~ "Anonymous authentication"
      end
    end

    test "speech keeps bearer authentication by default" do
      model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

      HTTPTest.stub(__MODULE__, fn req ->
        assert Request.get_header(req, "authorization") == "Bearer synthetic-api-key"
        HTTPTest.binary("synthetic-audio", "audio/mpeg")
      end)

      assert {:ok, %ReqLLM.Speech.Result{audio: "synthetic-audio"}} =
               ReqLLM.speak(model, "Hello",
                 api_key: "synthetic-api-key",
                 base_url: "http://example.invalid/v1",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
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

      assert request_header(request, "authorization") == "Bearer oauth-file-token-123"
    end

    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      {:error, error} = OpenAI.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      {:ok, wrong_model} = ReqLLM.model("groq:llama-3.1-8b-instant")

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               OpenAI.prepare_request(:chat, wrong_model, context, [])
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

  describe "body encoding & context translation" do
    test "build_body for chat with tools but no tool_choice" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "test_tool",
          description: "A test tool",
          parameter_schema: [
            name: [type: :string, required: true, doc: "A name parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          tools: [tool]
        )
        |> json_body()

      assert is_list(decoded["tools"])
      assert length(decoded["tools"]) == 1
      refute Map.has_key?(decoded, "tool_choice")

      [encoded_tool] = decoded["tools"]
      assert encoded_tool["function"]["name"] == "test_tool"
    end

    test "build_body for chat with tools and tool_choice" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      tool_choice = %{type: "function", function: %{name: "specific_tool"}}

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          tools: [tool],
          tool_choice: tool_choice
        )
        |> json_body()

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "specific_tool"}
             }
    end

    test "build_body for chat with tool_choice as string" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          tools: [tool],
          tool_choice: "required"
        )
        |> json_body()

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == "required"
    end

    test "build_body for chat with tool_choice as atom" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          tools: [tool],
          tool_choice: :required
        )
        |> json_body()

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == "required"
    end

    test "build_body preserves tool call IDs by default" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user("Add numbers"),
          ReqLLM.Context.assistant("",
            tool_calls: [
              %{id: "functions.add:0", name: "add", arguments: %{"a" => 1, "b" => 2}}
            ]
          ),
          ReqLLM.Context.tool_result("functions.add:0", "add", "3")
        ])

      decoded =
        OpenAI.build_body(:chat, model, context, api_mod: OpenAI.ChatAPI, stream: false)
        |> json_body()

      messages = decoded["messages"]

      assistant_message = Enum.find(messages, &(&1["role"] == "assistant"))
      tool_message = Enum.find(messages, &(&1["role"] == "tool"))

      assert get_in(assistant_message, ["tool_calls", Access.at(0), "id"]) == "functions.add:0"
      assert tool_message["tool_call_id"] == "functions.add:0"
    end

    test "build_body round trips matched tool exchanges in assistant call order" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      base_context = Context.new([Context.user("Get weather and time")])

      assistant =
        Context.assistant("",
          tool_calls: [
            {"get_weather", %{city: "Paris"}, id: "call_1"},
            {"get_time", %{timezone: "Europe/Paris"}, id: "call_2"}
          ],
          metadata: %{provider_native: %{response_id: "resp_123"}}
        )

      results = [
        Context.tool_result("call_2", "get_time", "10:00 CEST"),
        Context.tool_result("call_1", "72°F and sunny")
      ]

      assert {:ok, context} = Context.append_tool_exchange(base_context, assistant, results)

      decoded =
        OpenAI.build_body(:chat, model, context, api_mod: OpenAI.ChatAPI, stream: false)
        |> json_body()

      assistant_message = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))
      tool_messages = Enum.filter(decoded["messages"], &(&1["role"] == "tool"))

      assert Enum.map(assistant_message["tool_calls"], & &1["id"]) == ["call_1", "call_2"]
      assert Enum.map(tool_messages, & &1["tool_call_id"]) == ["call_1", "call_2"]
    end

    test "build_body for o1 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          max_completion_tokens: 1000
        )
        |> json_body()

      assert decoded["model"] == "o1-mini"
      assert decoded["max_completion_tokens"] == 1000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "build_body for o3 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o3-mini"})
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          max_completion_tokens: 2000
        )
        |> json_body()

      assert decoded["model"] == "o3-mini"
      assert decoded["max_completion_tokens"] == 2000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "build_body for gpt-5 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          max_completion_tokens: 2500,
          temperature: 0.7
        )
        |> json_body()

      assert decoded["model"] == "gpt-5"
      assert decoded["max_completion_tokens"] == 2500
      assert decoded["temperature"] == 0.7
      refute Map.has_key?(decoded, "max_tokens")
    end

    test "build_body for o4 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o4-mini"})
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          max_completion_tokens: 3000
        )
        |> json_body()

      assert decoded["model"] == "o4-mini"
      assert decoded["max_completion_tokens"] == 3000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "build_body for regular models uses max_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          max_tokens: 1500,
          temperature: 0.7
        )
        |> json_body()

      assert decoded["model"] == "gpt-4o"
      assert decoded["max_tokens"] == 1500
      assert decoded["temperature"] == 0.7
      refute Map.has_key?(decoded, "max_completion_tokens")
    end

    test "build_body for embedding operation" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"

      decoded =
        OpenAI.build_body(:embedding, model, text,
          api_mod: OpenAI.ChatAPI,
          dimensions: 512
        )
        |> json_body()

      assert decoded["model"] == "text-embedding-3-small"
      assert decoded["input"] == "Hello, world!"
      assert decoded["dimensions"] == 512
    end

    test "build_body includes service_tier when provided" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          service_tier: "auto"
        )
        |> json_body()

      assert decoded["service_tier"] == "auto"
    end

    test "build_body includes service_tier when provided as flex" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          service_tier: "flex"
        )
        |> json_body()

      assert decoded["service_tier"] == "flex"
    end

    test "build_body includes verbosity when provided as atom" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          provider_options: [verbosity: :low]
        )
        |> json_body()

      assert decoded["verbosity"] == "low"
    end

    test "build_body includes verbosity when provided as string" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          provider_options: [verbosity: "high"]
        )
        |> json_body()

      assert decoded["verbosity"] == "high"
    end

    test "build_body omits verbosity when not provided" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context, api_mod: OpenAI.ChatAPI)
        |> json_body()

      refute Map.has_key?(decoded, "verbosity")
    end
  end

  describe "response decoding" do
    test "decode_response for chat stamps chat_completions api_type" do
      context = context_fixture()
      model = "gpt-4o"

      mock_resp =
        HTTPResponse.new(
          status: 200,
          body: openai_format_json_fixture(model: model, content: "Hello world")
        )

      mock_req =
        Request.new(
          options: %{context: context, stream: false, model: model},
          private: %{context: context, operation: :chat}
        )

      assert {:ok, %ReqLLM.Response{} = response} = OpenAI.decode_response(mock_req, mock_resp)
      assert response.stream? == false
      assert response.model == model
      assert ReqLLM.Response.text(response) == "Hello world"
      assert length(response.context.messages) == 3
      assert response.finish_reason == :stop
      assert response.provider_meta["api_type"] == "chat_completions"
    end

    test "decode_response for embedding returns raw body" do
      mock_response_body = %{
        "object" => "list",
        "data" => [
          %{
            "object" => "embedding",
            "embedding" => [0.1, 0.2, 0.3],
            "index" => 0
          }
        ],
        "model" => "text-embedding-3-small",
        "usage" => %{
          "prompt_tokens" => 5,
          "total_tokens" => 5
        }
      }

      mock_resp = HTTPResponse.new(status: 200, body: mock_response_body)

      mock_req =
        Request.new(
          options: %{operation: :embedding, id: "text-embedding-3-small"},
          private: %{operation: :embedding}
        )

      assert {:ok, decoded} = OpenAI.decode_response(mock_req, mock_resp)
      assert decoded == mock_response_body
    end
  end

  describe "option translation" do
    test "provider implements translate_options/3" do
      assert function_exported?(OpenAI, :translate_options, 3)
    end

    test "translate_options passes through normal options unchanged" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      opts = [temperature: 0.7, max_tokens: 1000]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end

    test "translate_options for o1 models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")

      opts = [max_tokens: 1000, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 1000
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :top_p)
      assert length(warnings) == 3
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for o3 models renames max_tokens and drops temperature" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o3-mini"})

      opts = [max_tokens: 2000, temperature: 1.0, frequency_penalty: 0.1]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2000
      assert translated_opts[:frequency_penalty] == 0.1
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ ":temperature"))
    end

    test "translate_options for regular models passes through unchanged" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      opts = [max_tokens: 1000, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end

    test "translate_options for chat-latest renames max_tokens" do
      {:ok, model} = ReqLLM.model("openai:chat-latest")

      opts = [max_tokens: 1000, temperature: 0.7]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 1000
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "temperature=1"))
    end

    test "translate_options defaults audio output for gpt-audio chat models" do
      {:ok, model} = ReqLLM.model("openai:gpt-audio-mini")

      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, max_tokens: 1000)

      assert translated_opts[:modalities] == ["text", "audio"]
      assert translated_opts[:audio] == %{voice: "alloy", format: "mp3"}
      assert warnings == []
    end

    test "translate_options for gpt-5 models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      opts = [max_tokens: 1500, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 1500
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :top_p)
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 3
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for gpt-5-mini models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-mini")
      opts = [max_tokens: 2500, temperature: 0.5]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2500
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for gpt-5-pro forces high reasoning effort" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-pro")
      opts = [max_tokens: 2500, reasoning_effort: :low]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2500
      assert translated_opts[:reasoning_effort] == "high"
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert Enum.any?(warnings, &(&1 =~ "GPT-5 Pro only supports"))
    end

    test "translate_options for gpt-5-pro defaults reasoning effort to high" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-pro")
      opts = [max_tokens: 2500]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:reasoning_effort] == "high"
      assert Enum.any?(warnings, &(&1 =~ "Set :reasoning_effort to high"))
    end

    test "translate_options for o4 models renames max_tokens and drops temperature" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o4-mini"})
      opts = [max_tokens: 3000, temperature: 0.8]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 3000
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ ":temperature"))
    end

    test "translate_options for non-chat operations passes through unchanged" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")

      opts = [max_tokens: 1000, temperature: 0.7]
      {translated_opts, warnings} = OpenAI.translate_options(:embedding, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end
  end

  describe "embedding support" do
    test "prepare_request for embedding with all options" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-large")
      text = "Sample text for embedding"
      opts = [dimensions: 1024, encoding_format: "float", user: "test-user"]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)
      body = decoded_request_body(request)

      assert request.private[:operation] == :embedding
      assert body["input"] == text
      assert body["dimensions"] == 1024
      assert body["encoding_format"] == "float"
      assert body["user"] == "test-user"
    end

    test "build_body for embedding with optional parameters" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-large")

      decoded =
        OpenAI.build_body(:embedding, model, "Test embedding text",
          api_mod: OpenAI.ChatAPI,
          provider_options: [dimensions: 512, encoding_format: "base64"],
          user: "test-user-123"
        )
        |> json_body()

      assert decoded["model"] == "text-embedding-3-large"
      assert decoded["input"] == "Test embedding text"
      assert decoded["dimensions"] == 512
      assert decoded["encoding_format"] == "base64"
      assert decoded["user"] == "test-user-123"
    end
  end

  describe "error handling & robustness" do
    test "prepare_request rejects invalid model provider" do
      {:ok, wrong_model} = ReqLLM.model("groq:llama-3.1-8b-instant")

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               OpenAI.prepare_request(:chat, wrong_model, "Hello", [])
    end
  end

  describe "OpenAI adapter classification" do
    test "classifies gpt-4.1 as Responses without reasoning defaults" do
      refute ReqLLM.Providers.OpenAI.AdapterHelpers.reasoning_model?("gpt-4.1-mini")
      assert ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?("gpt-4.1-mini")
    end

    test "classifies search-preview models as Chat Completions only" do
      alias ReqLLM.Providers.OpenAI.AdapterHelpers

      for id <- ["gpt-4o-search-preview", "gpt-4o-mini-search-preview"] do
        assert AdapterHelpers.search_preview_model?(id)
        refute AdapterHelpers.responses_model?(id)
      end

      refute AdapterHelpers.search_preview_model?("gpt-4o-mini")
      assert AdapterHelpers.responses_model?("gpt-4o-mini")
    end
  end

  describe "ResponsesAPI json_schema support" do
    test "ResponsesAPI omits encrypted reasoning include for non-reasoning models" do
      model = ReqLLM.model!("openai:gpt-4.1-mini")

      body =
        ReqLLM.Providers.OpenAI.ResponsesAPI.build_body(:chat, model, context_fixture(), [])
        |> json_body()

      refute Map.has_key?(body, "include")
    end

    test "ResponsesAPI includes encrypted reasoning content for reasoning models" do
      model = ReqLLM.model!("openai:gpt-5-nano")

      body =
        ReqLLM.Providers.OpenAI.ResponsesAPI.build_body(:chat, model, context_fixture(), [])
        |> json_body()

      assert body["include"] == ["reasoning.encrypted_content"]
    end

    test "ResponsesAPI encode_text_format transforms response_format to flattened text.format" do
      schema = [
        name: [type: :string, required: true],
        title: [type: :string, required: true]
      ]

      json_schema = ReqLLM.Schema.to_json(schema)

      json_schema =
        json_schema
        |> Map.put("required", Map.keys(json_schema["properties"]))
        |> Map.put("additionalProperties", false)

      response_format = %{
        type: "json_schema",
        json_schema: %{
          name: "output_schema",
          strict: true,
          schema: json_schema
        }
      }

      text_format = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_text_format(response_format)

      assert text_format["format"]["type"] == "json_schema"
      assert text_format["format"]["name"] == "output_schema"
      assert text_format["format"]["strict"] == true
      assert text_format["format"]["schema"] != nil
      refute Map.has_key?(text_format["format"], "json_schema")
    end

    test "ResponsesAPI includes text parameter in request body with name at format level" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      schema = [
        name: [type: :string, required: true],
        title: [type: :string, required: true]
      ]

      json_schema = ReqLLM.Schema.to_json(schema)

      json_schema =
        json_schema
        |> Map.put("required", Map.keys(json_schema["properties"]))
        |> Map.put("additionalProperties", false)

      response_format = %{
        type: "json_schema",
        json_schema: %{
          name: "output_schema",
          strict: true,
          schema: json_schema
        }
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Generate a person"}]
          }
        ]
      }

      body =
        ReqLLM.Providers.OpenAI.ResponsesAPI.build_body(:chat, model, context,
          provider_options: [response_format: response_format]
        )
        |> json_body()

      assert Map.has_key?(body, "text")
      assert body["text"]["format"]["type"] == "json_schema"
      assert body["text"]["format"]["name"] == "output_schema"
      assert body["text"]["format"]["strict"] == true
      assert body["text"]["format"]["schema"] != nil
      assert body["text"]["format"]["schema"]["type"] == "object"
      assert Map.has_key?(body["text"]["format"]["schema"], "properties")
    end

    test "ResponsesAPI decode_response extracts and validates object from json_schema response" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      schema = [
        name: [type: :string, required: true]
      ]

      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      mock_response_body = %{
        "id" => "resp_test123",
        "model" => "gpt-5-nano-2025-08-07",
        "object" => "response",
        "status" => "completed",
        "output" => [],
        "output_text" => ~s({"name":"Mara Ellington"}),
        "usage" => %{
          "input_tokens" => 31,
          "output_tokens" => 594,
          "reasoning_tokens" => 576
        }
      }

      mock_resp = HTTPResponse.new(status: 200, body: mock_response_body)

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Generate a person"}]
          }
        ]
      }

      mock_req =
        Request.new(
          options: %{
            context: context,
            model: model.model,
            operation: :object,
            compiled_schema: compiled_schema
          },
          private: %{
            model: model,
            req_llm_model: model,
            context: context,
            operation: :object,
            compiled_schema: compiled_schema
          }
        )

      assert {:ok, %ReqLLM.Response{} = response} =
               ReqLLM.Providers.OpenAI.ResponsesAPI.decode_response(mock_req, mock_resp)

      assert response.object != nil
      assert response.object["name"] == "Mara Ellington"

      text = ReqLLM.Response.text(response)
      assert text == ~s({"name":"Mara Ellington"})
    end
  end

  describe "attachment validation" do
    test "accepts image attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "accepts jpeg, gif, and webp attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      for mime <- ~w(image/jpeg image/gif image/webp) do
        part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image", mime)
        message = %ReqLLM.Message{role: :user, content: [part]}
        context = %ReqLLM.Context{messages: [message]}

        assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
      end
    end

    test "Chat API rejects PDF attachments with clear error" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})

      pdf_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "doc.pdf", "application/pdf")
      message = %ReqLLM.Message{role: :user, content: [pdf_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "only supports image attachments"
      assert error.parameter =~ "application/pdf"
    end

    test "rejects text file attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      text_part = ReqLLM.Message.ContentPart.file("content", "file.txt", "text/plain")
      message = %ReqLLM.Message{role: :user, content: [text_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "text/plain"
    end

    test "allows mixed text and image content" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      text_part = ReqLLM.Message.ContentPart.text("Describe this image")
      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [text_part, image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API accepts PDF attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      pdf_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "doc.pdf", "application/pdf")
      message = %ReqLLM.Message{role: :user, content: [pdf_part]}
      context = %ReqLLM.Context{messages: [message]}

      assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API accepts image attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "photo.jpg", "image/jpeg")
      message = %ReqLLM.Message{role: :user, content: [image_part]}
      context = %ReqLLM.Context{messages: [message]}

      assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API rejects unsupported file types" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      text_part = ReqLLM.Message.ContentPart.file("content", "file.txt", "text/plain")
      message = %ReqLLM.Message{role: :user, content: [text_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "text/plain"
    end
  end

  describe "logprobs support" do
    test "build_body includes logprobs when openai_logprobs is true" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          provider_options: [openai_logprobs: true]
        )
        |> json_body()

      assert decoded["logprobs"] == true
      refute Map.has_key?(decoded, "top_logprobs")
    end

    test "build_body includes top_logprobs when openai_top_logprobs is set" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context,
          api_mod: OpenAI.ChatAPI,
          stream: false,
          provider_options: [openai_logprobs: true, openai_top_logprobs: 5]
        )
        |> json_body()

      assert decoded["logprobs"] == true
      assert decoded["top_logprobs"] == 5
    end

    test "build_body omits logprobs when not requested" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      decoded =
        OpenAI.build_body(:chat, model, context, api_mod: OpenAI.ChatAPI, stream: false)
        |> json_body()

      refute Map.has_key?(decoded, "logprobs")
      refute Map.has_key?(decoded, "top_logprobs")
    end

    test "decode_response extracts logprobs into provider_meta" do
      mock_response_body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-3.5-turbo",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Hello!"},
            "finish_reason" => "stop",
            "logprobs" => %{
              "content" => [
                %{"token" => "Hello", "logprob" => -0.03, "bytes" => [72], "top_logprobs" => []},
                %{"token" => "!", "logprob" => 0.0, "bytes" => [33], "top_logprobs" => []}
              ]
            }
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = HTTPResponse.new(status: 200, body: mock_response_body)

      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      mock_req =
        Request.new(
          options: %{context: context, stream: false, model: model.model},
          private: %{model: model, context: context}
        )

      assert {:ok, %ReqLLM.Response{} = response} = OpenAI.decode_response(mock_req, mock_resp)
      logprobs = response.provider_meta[:logprobs]

      assert is_list(logprobs)
      assert length(logprobs) == 2
      assert Enum.at(logprobs, 0)["token"] == "Hello"
      assert Enum.at(logprobs, 0)["logprob"] == -0.03
      assert Enum.at(logprobs, 1)["token"] == "!"
    end

    test "decode_response leaves provider_meta without logprobs key when not present" do
      mock_response_body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-3.5-turbo",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Hello!"},
            "finish_reason" => "stop",
            "logprobs" => nil
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = HTTPResponse.new(status: 200, body: mock_response_body)

      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      mock_req =
        Request.new(
          options: %{context: context, stream: false, model: model.model},
          private: %{model: model, context: context}
        )

      assert {:ok, %ReqLLM.Response{} = response} = OpenAI.decode_response(mock_req, mock_resp)
      refute Map.has_key?(response.provider_meta, :logprobs)
    end

    test "decode_response extracts audio transcript as response text" do
      mock_response_body = %{
        "id" => "chatcmpl-audio",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-audio-mini",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "audio" => %{"id" => "audio-1", "data" => "abc", "transcript" => "pong"}
            },
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = HTTPResponse.new(status: 200, body: mock_response_body)

      {:ok, model} = ReqLLM.model("openai:gpt-audio-mini")
      context = context_fixture()

      mock_req =
        Request.new(
          options: %{context: context, stream: false, model: model.id},
          private: %{model: model, context: context}
        )

      assert {:ok, %ReqLLM.Response{} = response} = OpenAI.decode_response(mock_req, mock_resp)
      assert ReqLLM.Response.text(response) == "pong"
    end

    test "openai_logprobs schema option is valid" do
      valid_keys = OpenAI.provider_schema().schema |> Keyword.keys()
      assert :openai_logprobs in valid_keys
      assert :openai_top_logprobs in valid_keys
    end

    test "openai_top_logprobs rejects values outside 0-20" do
      schema = OpenAI.provider_schema()

      assert {:ok, _} = NimbleOptions.validate([openai_top_logprobs: 0], schema)
      assert {:ok, _} = NimbleOptions.validate([openai_top_logprobs: 20], schema)
      assert {:error, _} = NimbleOptions.validate([openai_top_logprobs: 21], schema)
      assert {:error, _} = NimbleOptions.validate([openai_top_logprobs: -1], schema)
    end
  end

  describe "ResponsesAPI tool encoding" do
    test "passes through built-in hosted tool definitions" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Search the web"}]
          }
        ]
      }

      body =
        ReqLLM.Providers.OpenAI.ResponsesAPI.build_body(:chat, model, context,
          tools: [%{"type" => "web_search"}, %{"type" => "image_generation"}]
        )
        |> json_body()

      assert Enum.map(body["tools"], & &1["type"]) == ["web_search", "image_generation"]
    end

    test "passes through the tool_search built-in and marks deferred functions" do
      {:ok, model} = ReqLLM.model("openai:gpt-5.4")

      deferred =
        ReqLLM.Tool.new!(
          name: "deferred_tool",
          description: "Loads on demand",
          parameter_schema: [name: [type: :string, required: true]],
          callback: fn _ -> {:ok, "result"} end,
          provider_options: [openai: [defer_loading: true]]
        )

      direct =
        ReqLLM.Tool.new!(
          name: "direct_tool",
          description: "Always loaded",
          parameter_schema: [name: [type: :string, required: true]],
          callback: fn _ -> {:ok, "result"} end
        )

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Find a tool"}]
          }
        ]
      }

      body =
        ReqLLM.Providers.OpenAI.ResponsesAPI.build_body(:chat, model, context,
          tools: [%{type: "tool_search"}, direct, deferred]
        )
        |> json_body()

      [search, direct_encoded, deferred_encoded] = body["tools"]
      assert search == %{"type" => "tool_search"}
      assert direct_encoded["name"] == "direct_tool"
      refute Map.has_key?(direct_encoded, "defer_loading")
      assert deferred_encoded["name"] == "deferred_tool"
      assert deferred_encoded["defer_loading"] == true
    end
  end

  describe "Decisions routing" do
    test "provider schema accepts safety identifiers" do
      schema = OpenAI.provider_schema()

      assert {:ok, _opts} = NimbleOptions.validate([safety_identifier: "tenant-123"], schema)
      assert {:error, _error} = NimbleOptions.validate([safety_identifier: 123], schema)
    end

    test "raw response detection selects Decisions after existing object discriminators" do
      decisions = %{
        "model" => "gpt-6-luna",
        "answers" => [%{"name" => "urgent", "type" => "predicate", "probability" => 0.9}],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      }

      request = Request.new(options: %{model: "gpt-6-luna"}, private: %{})
      response = HTTPResponse.new(status: 200, body: decisions)
      {:ok, decoded} = OpenAI.decode_response(request, response)

      assert decoded.object["urgent"] == %{"type" => "boolean", "probability" => 0.9}
      assert decoded.provider_meta["api_type"] == "decisions"

      chat = %{
        "object" => "chat.completion",
        "id" => "chat-1",
        "model" => "gpt-4o",
        "answers" => [],
        "choices" => [
          %{
            "message" => %{"role" => "assistant", "content" => "chat"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      }

      chat_request =
        Request.new(
          options: %{model: "gpt-4o", context: ReqLLM.Context.new()},
          private: %{context: ReqLLM.Context.new()}
        )

      {:ok, chat_decoded} =
        OpenAI.decode_response(chat_request, HTTPResponse.new(status: 200, body: chat))

      assert ReqLLM.Response.text(chat_decoded) == "chat"
      assert chat_decoded.provider_meta["api_type"] == "chat_completions"

      responses = %{
        "object" => "response",
        "id" => "resp-1",
        "model" => "gpt-5",
        "answers" => [],
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "response"}]
          }
        ],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      }

      responses_request =
        Request.new(
          options: %{model: "gpt-5", context: ReqLLM.Context.new()},
          private: %{context: ReqLLM.Context.new()}
        )

      {:ok, responses_decoded} =
        OpenAI.decode_response(responses_request, HTTPResponse.new(status: 200, body: responses))

      assert ReqLLM.Response.text(responses_decoded) == "response"
      assert responses_decoded.provider_meta["api_type"] == "responses"
    end
  end
end
