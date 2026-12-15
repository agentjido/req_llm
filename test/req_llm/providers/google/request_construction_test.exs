defmodule ReqLLM.Providers.Google.RequestConstructionTest do
  @moduledoc """
  Google provider contract, request preparation, and basic body construction.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Google

  describe "provider contract" do
    test "provider_extended_generation_schema includes both base and provider options" do
      extended_schema = Google.provider_extended_generation_schema()
      extended_keys = extended_schema.schema |> Keyword.keys()

      # Should include all core generation keys
      core_keys = ReqLLM.Provider.Options.all_generation_keys()
      core_without_meta = Enum.reject(core_keys, &(&1 == :provider_options))

      for core_key <- core_without_meta do
        assert core_key in extended_keys,
               "Extended schema missing core key: #{core_key}"
      end

      # Should include provider-specific keys
      provider_keys = Google.provider_schema().schema |> Keyword.keys()

      for provider_key <- provider_keys do
        assert provider_key in extended_keys,
               "Extended schema missing provider key: #{provider_key}"
      end
    end
  end

  describe "request preparation & pipeline wiring" do
    test "prepare_request creates configured request" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()
      opts = [temperature: 0.7, max_tokens: 100]

      {:ok, request} = Google.prepare_request(:chat, model, context, opts)

      assert %Req.Request{} = request
      assert request.url.path == "/models/#{model.model}:generateContent"
      assert request.method == :post
    end

    test "prepare_request for streaming creates streaming endpoint" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()
      opts = [api_key: "test-key-12345", temperature: 0.7, max_tokens: 100, stream: true]

      {:ok, request} = Google.prepare_request(:chat, model, context, opts)

      assert %Req.Request{} = request
      assert request.url.path == "/models/#{model.model}:streamGenerateContent"
      assert request.method == :post
      assert request.options[:params] == [alt: "sse"]
      assert Req.Request.get_header(request, "x-goog-api-key") == ["test-key-12345"]
    end

    test "attach configures authentication and pipeline" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      opts = [api_key: "test-key-12345", temperature: 0.5, max_tokens: 50]

      request = Req.new() |> Google.attach(model, opts)

      # Verify core options
      assert request.options[:model] == model.model
      assert request.options[:temperature] == 0.5
      assert request.options[:max_tokens] == 50

      assert Req.Request.get_header(request, "x-goog-api-key") == ["test-key-12345"]
      refute Keyword.has_key?(request.options[:params] || [], :key)

      # Verify pipeline steps
      request_steps = Keyword.keys(request.request_steps)
      response_steps = Keyword.keys(request.response_steps)

      assert :llm_encode_body in request_steps
      assert :llm_decode_response in response_steps
    end

    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      # Unsupported operation
      {:error, error} = Google.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      # Provider mismatch
      {:ok, wrong_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        Req.new() |> Google.attach(wrong_model, [])
      end
    end
  end

  describe "body encoding & context translation" do
    test "encode_body without tools" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      # Create a mock request with the expected structure
      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      # Test the encode_body function directly
      updated_request = Google.encode_body(mock_request)

      assert is_binary(IO.iodata_to_binary(ReqLLM.Test.Helpers.json_iodata(updated_request)))
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      # Should have Google's structure
      assert is_list(decoded["contents"])
      # Only user message, system is separate
      assert length(decoded["contents"]) == 1
      refute Map.has_key?(decoded, "tools")

      # Check generationConfig
      assert Map.has_key?(decoded, "generationConfig")
      assert decoded["generationConfig"]["candidateCount"] == 1

      # Check system instruction is separate
      assert Map.has_key?(decoded, "systemInstruction")
      assert decoded["systemInstruction"]["parts"]

      # Only user message in contents now
      [user_msg] = decoded["contents"]
      assert user_msg["role"] == "user"
      assert is_list(user_msg["parts"])
    end

    test "encode_body with Google-specific options" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      safety_settings = [
        %{
          "category" => "HARM_CATEGORY_HARASSMENT",
          "threshold" => "BLOCK_MEDIUM_AND_ABOVE"
        }
      ]

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          google_safety_settings: safety_settings,
          google_candidate_count: 2,
          temperature: 0.8,
          max_tokens: 500
        ]
      }

      updated_request = Google.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      # Check safety settings
      assert decoded["safetySettings"] == safety_settings

      # Check generation config with Google parameter names
      gen_config = decoded["generationConfig"]
      assert gen_config["temperature"] == 0.8
      assert gen_config["maxOutputTokens"] == 500
      assert gen_config["candidateCount"] == 2
    end

    test "encode_body includes thinkingLevel in generationConfig" do
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: "gemini-3-flash",
          stream: false,
          google_thinking_level: :medium
        ]
      }

      updated_request = Google.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      thinking_config = decoded["generationConfig"]["thinkingConfig"]
      assert thinking_config["thinkingLevel"] == "medium"
      assert thinking_config["includeThoughts"] == true
      refute Map.has_key?(thinking_config, "thinkingBudget")
    end

    test "encode_body includes thinkingBudget in generationConfig" do
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: "gemini-2.5-flash",
          stream: false,
          google_thinking_budget: 8_192
        ]
      }

      updated_request = Google.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      thinking_config = decoded["generationConfig"]["thinkingConfig"]
      assert thinking_config["thinkingBudget"] == 8_192
      assert thinking_config["includeThoughts"] == true
      refute Map.has_key?(thinking_config, "thinkingLevel")
    end

    for {model_id, thinking_opts, expected} <- [
          {"gemini-2.5-flash", [google_thinking_budget: 2048], %{"thinkingBudget" => 2048}},
          {"gemini-3.1-pro-preview", [google_thinking_level: :low], %{"thinkingLevel" => "low"}}
        ],
        stream <- [false, true],
        include_thoughts <- [nil, false, true] do
      test "honors include thoughts #{inspect(include_thoughts)} for #{model_id} (stream=#{stream})" do
        model = ReqLLM.model!("google:" <> unquote(model_id))
        context = context_fixture()

        opts = [
          api_key: "test",
          provider_options: [
            {:google_include_thoughts, unquote(include_thoughts)} | unquote(thinking_opts)
          ]
        ]

        opts =
          if unquote(include_thoughts) == nil do
            update_in(opts[:provider_options], &Keyword.delete(&1, :google_include_thoughts))
          else
            opts
          end

        body =
          if unquote(stream) do
            {:ok, request} = Google.attach_stream(model, context, opts, nil)
            Jason.decode!(request.body)
          else
            {:ok, request} = Google.prepare_request(:chat, model, context, opts)
            request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
          end

        assert body["generationConfig"]["thinkingConfig"] ==
                 Map.put(
                   unquote(Macro.escape(expected)),
                   "includeThoughts",
                   unquote(include_thoughts) != false
                 )
      end
    end

    test "encode_body raises when both google_thinking_level and google_thinking_budget are set" do
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: "gemini-3-flash",
          stream: false,
          google_thinking_level: :high,
          google_thinking_budget: 8_192
        ]
      }

      assert_raise ArgumentError,
                   ~r/google_thinking_budget and google_thinking_level cannot be combined/,
                   fn -> Google.encode_body(mock_request) end
    end

    test "encode_body for embedding operation" do
      mock_request = %Req.Request{
        options: [
          operation: :embedding,
          id: "gemini-embedding-001",
          text: "Hello, world!",
          dimensions: 768
        ]
      }

      updated_request = Google.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      # Check embedding-specific structure
      assert decoded["model"] == "models/gemini-embedding-001"
      assert decoded["content"]["parts"] == [%{"text" => "Hello, world!"}]
      assert decoded["outputDimensionality"] == 768
    end
  end

  describe "object generation with native JSON mode" do
    test "prepare_request creates configured embedding request" do
      {:ok, model} = ReqLLM.model("google:gemini-embedding-001")
      text = "Hello, world!"
      opts = [dimensions: 768]

      {:ok, request} = Google.prepare_request(:embedding, model, text, opts)

      assert request.method == :post
      assert request.url.path == "/models/gemini-embedding-001:embedContent"

      # Check request options contain embedding-specific data
      assert request.options[:text] == text
      assert request.options[:operation] == :embedding
      assert request.options[:dimensions] == 768
    end
  end

  describe "google_cache_control option" do
    setup do
      tool =
        ReqLLM.Tool.new!(
          name: "get_weather",
          description: "Get the weather in a city",
          parameter_schema: [city: [type: :string, required: true]],
          callback: fn _ -> {:ok, "sunny"} end
        )

      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, model: ReqLLM.model!("google:gemini-2.5-flash"), tool: tool, schema: schema}
    end

    test "chat body carries top-level cacheControl", %{model: model} do
      assert {:ok, request} =
               Google.prepare_request(:chat, model, "Hello",
                 api_key: "test",
                 provider_options: [google_cache_control: %{mode: "OFF"}]
               )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["cacheControl"] == %{"mode" => "OFF"}
      refute Map.has_key?(body["generationConfig"] || %{}, "cacheControl")
    end

    test "tool body carries top-level cacheControl", %{model: model, tool: tool} do
      assert {:ok, request} =
               Google.prepare_request(:chat, model, "Weather in Madrid?",
                 api_key: "test",
                 tools: [tool],
                 provider_options: [google_cache_control: %{mode: "OFF"}]
               )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["cacheControl"] == %{"mode" => "OFF"}
      assert [%{"functionDeclarations" => [%{"name" => "get_weather"}]}] = body["tools"]
    end

    test "object body carries top-level cacheControl", %{model: model, schema: schema} do
      assert {:ok, request} =
               Google.prepare_request(:object, model, context_fixture(),
                 api_key: "test",
                 compiled_schema: schema,
                 provider_options: [google_cache_control: %{mode: "OFF"}]
               )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["cacheControl"] == %{"mode" => "OFF"}
      assert body["generationConfig"]["responseMimeType"] == "application/json"
    end

    test "streaming body carries top-level cacheControl", %{model: model, tool: tool} do
      context = Context.new([Context.user("Weather in Madrid?")])

      assert {:ok, request} =
               Google.attach_stream(
                 model,
                 context,
                 [
                   api_key: "test",
                   tools: [tool],
                   provider_options: [google_cache_control: %{mode: "OFF"}]
                 ],
                 nil
               )

      body = Jason.decode!(request.body)

      assert body["cacheControl"] == %{"mode" => "OFF"}
      assert [%{"functionDeclarations" => [%{"name" => "get_weather"}]}] = body["tools"]
    end

    test "object streams use the cache control format for the selected API", %{
      model: model,
      schema: schema
    } do
      for {api, key, mode} <- [
            {:generate_content, "cacheControl", "OFF"},
            {:interactions, "cache_control", "off"}
          ] do
        opts = [
          api_key: "test",
          operation: :object,
          compiled_schema: schema,
          provider_options: [google_api: api, google_cache_control: %{mode: "OFF"}]
        ]

        assert {:ok, request} = Google.attach_stream(model, context_fixture(), opts, nil)
        assert Jason.decode!(request.body)[key] == %{"mode" => mode}
      end
    end

    test "bodies omit cacheControl by default", %{model: model, schema: schema} do
      assert {:ok, request} = Google.prepare_request(:chat, model, "Hello", api_key: "test")
      chat = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
      refute Map.has_key?(chat, "cacheControl")

      assert {:ok, object_request} =
               Google.prepare_request(:object, model, context_fixture(),
                 api_key: "test",
                 compiled_schema: schema
               )

      object = object_request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
      refute Map.has_key?(object, "cacheControl")

      assert {:ok, stream_request} =
               Google.attach_stream(
                 model,
                 Context.new([Context.user("Hello")]),
                 [api_key: "test"],
                 nil
               )

      refute Map.has_key?(Jason.decode!(stream_request.body), "cacheControl")
    end
  end
end
