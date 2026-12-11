defmodule ReqLLM.Providers.Google.RequestConstructionTest do
  @moduledoc """
  Google provider contract, request preparation, and basic body construction.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Google

  describe "provider contract" do
    test "provider_extended_generation_schema includes both base and provider options" do
      extended_schema = Google.provider_extended_generation_schema()
      extended_keys = extended_schema.schema |> Keyword.keys()

      core_keys = ReqLLM.Provider.Options.all_generation_keys()
      core_without_meta = Enum.reject(core_keys, &(&1 == :provider_options))

      for core_key <- core_without_meta do
        assert core_key in extended_keys,
               "Extended schema missing core key: #{core_key}"
      end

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

      assert %Request{} = request
      assert request.url == "/models/#{model.id}:generateContent"
      assert request.method == :post
    end

    test "prepare_request for streaming creates streaming endpoint" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()
      opts = [api_key: "test-key-12345", temperature: 0.7, max_tokens: 100, stream: true]

      {:ok, request} = Google.prepare_request(:chat, model, context, opts)

      assert %Request{} = request
      assert request.url == "/models/#{model.id}:streamGenerateContent"
      assert request.method == :post
      assert request.params == [alt: "sse"]
      assert request_header(request, "x-goog-api-key") == "test-key-12345"
      assert request_header(request, "accept") == "text/event-stream"
    end

    test "prepare_request configures authentication, options, and body" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()
      opts = [api_key: "test-key-12345", temperature: 0.5, max_tokens: 50]

      {:ok, request} = Google.prepare_request(:chat, model, context, opts)

      assert %Request{} = request
      stored_model = Request.get_private(request, :model)
      assert stored_model.id == model.id
      assert stored_model.provider == model.provider
      assert Request.get_private(request, :provider_mod) == Google
      assert Request.get_private(request, :operation) == :chat
      assert request_header(request, "x-goog-api-key") == "test-key-12345"
      refute Keyword.has_key?(request.params, :key)

      body = decoded_request_body(request)
      assert body["generationConfig"]["temperature"] == 0.5
      assert body["generationConfig"]["maxOutputTokens"] == 50
    end

    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      {:error, error} = Google.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      {:ok, wrong_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               Google.prepare_request(:chat, wrong_model, context, [])
    end
  end

  describe "body encoding & context translation" do
    test "build_body without tools" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      body = Google.build_body(:chat, model, context, stream: false)

      assert is_binary(IO.iodata_to_binary(ReqLLM.Test.Helpers.json_iodata(body)))
      decoded = decoded_request_body(body)

      assert is_list(decoded["contents"])
      assert length(decoded["contents"]) == 1
      refute Map.has_key?(decoded, "tools")

      assert Map.has_key?(decoded, "generationConfig")
      assert decoded["generationConfig"]["candidateCount"] == 1

      assert Map.has_key?(decoded, "systemInstruction")
      assert decoded["systemInstruction"]["parts"]

      [user_msg] = decoded["contents"]
      assert user_msg["role"] == "user"
      assert is_list(user_msg["parts"])
    end

    test "build_body with Google-specific options" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      safety_settings = [
        %{
          "category" => "HARM_CATEGORY_HARASSMENT",
          "threshold" => "BLOCK_MEDIUM_AND_ABOVE"
        }
      ]

      decoded =
        :chat
        |> Google.build_body(model, context,
          stream: false,
          google_safety_settings: safety_settings,
          google_candidate_count: 2,
          temperature: 0.8,
          max_tokens: 500
        )
        |> decoded_request_body()

      assert decoded["safetySettings"] == safety_settings

      gen_config = decoded["generationConfig"]
      assert gen_config["temperature"] == 0.8
      assert gen_config["maxOutputTokens"] == 500
      assert gen_config["candidateCount"] == 2
    end

    test "build_body includes thinkingLevel in generationConfig" do
      context = context_fixture()

      decoded =
        :chat
        |> Google.build_body("gemini-3-flash", context,
          stream: false,
          google_thinking_level: :medium
        )
        |> decoded_request_body()

      thinking_config = decoded["generationConfig"]["thinkingConfig"]
      assert thinking_config["thinkingLevel"] == "medium"
      assert thinking_config["includeThoughts"] == true
      refute Map.has_key?(thinking_config, "thinkingBudget")
    end

    test "build_body includes thinkingBudget in generationConfig" do
      context = context_fixture()

      decoded =
        :chat
        |> Google.build_body("gemini-2.5-flash", context,
          stream: false,
          google_thinking_budget: 8_192
        )
        |> decoded_request_body()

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
          stream: unquote(stream),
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

        {:ok, request} = Google.prepare_request(:chat, model, context, opts)
        body = decoded_request_body(request)

        assert body["generationConfig"]["thinkingConfig"] ==
                 Map.put(
                   unquote(Macro.escape(expected)),
                   "includeThoughts",
                   unquote(include_thoughts) != false
                 )
      end
    end

    test "build_body raises when both google_thinking_level and google_thinking_budget are set" do
      context = context_fixture()

      assert_raise ArgumentError,
                   ~r/google_thinking_budget and google_thinking_level cannot be combined/,
                   fn ->
                     Google.build_body(:chat, "gemini-3-flash", context,
                       stream: false,
                       google_thinking_level: :high,
                       google_thinking_budget: 8_192
                     )
                   end
    end

    test "build_body for embedding operation" do
      decoded =
        :embedding
        |> Google.build_body("gemini-embedding-001", "Hello, world!", dimensions: 768)
        |> decoded_request_body()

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
      assert request.url == "/models/gemini-embedding-001:embedContent"
      assert Request.get_private(request, :text) == text
      assert Request.get_private(request, :operation) == :embedding
      assert Request.get_private(request, :options)[:dimensions] == 768

      body = decoded_request_body(request)
      assert body["content"]["parts"] == [%{"text" => text}]
      assert body["outputDimensionality"] == 768
    end
  end
end
