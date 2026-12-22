defmodule ReqLLM.Providers.Google.ApiVersionOptionsTest do
  @moduledoc """
  Google API version, API mode and reasoning option handling during request preparation.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Providers.Google

  setup do
    tool =
      ReqLLM.Tool.new!(
        name: "lookup",
        description: "Lookup",
        parameter_schema: [q: [type: :string]],
        callback: fn _ -> {:ok, "x"} end
      )

    %{tool: tool}
  end

  describe "google_api_version" do
    test "v1 switches the default base URL to the v1 endpoint" do
      {:ok, request} =
        Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hi",
          provider_options: [google_api_version: "v1"]
        )

      assert request.options[:base_url] == "https://generativelanguage.googleapis.com/v1"
    end

    test "v1 rejects function calling", %{tool: tool} do
      assert {:error, %Parameter{parameter: parameter}} =
               Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hi",
                 tools: [tool],
                 provider_options: [google_api_version: "v1"]
               )

      assert parameter =~ "function calling (tools) requires google_api_version: \"v1beta\""
    end

    test "string-keyed provider options are read" do
      {:ok, request} =
        Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hi",
          provider_options: %{"google_api_version" => "v1"}
        )

      assert request.options[:base_url] == "https://generativelanguage.googleapis.com/v1"
    end
  end

  describe "google_api mode" do
    test "image requests reject Interactions mode" do
      assert {:error, %Parameter{parameter: parameter}} =
               Google.prepare_request(:image, "google:gemini-2.5-flash-image", "A cat",
                 google_api: :interactions
               )

      assert parameter =~ "only supported for :chat and :object operations"
    end

    test "Interactions built-in tools count as tools for pre-Gemini-3 object requests" do
      {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string])

      assert {:error, %Parameter{parameter: parameter}} =
               Google.prepare_request(:object, "google:gemini-2.5-flash", "Hi",
                 compiled_schema: schema,
                 google_api: :interactions,
                 provider_options: [google_code_execution: true]
               )

      assert parameter =~ "tools are not supported with :object operation on pre-Gemini-3"
    end
  end

  describe "reasoning_effort in provider_options" do
    test "an explicit thinking level wins on Gemini 3" do
      {:ok, request} =
        Google.prepare_request(:chat, "google:gemini-3-flash-preview", "Hi",
          provider_options: [reasoning_effort: :high, google_thinking_level: :low]
        )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
      assert body["generationConfig"]["thinkingConfig"]["thinkingLevel"] == "low"
    end

    test "a positive explicit thinking budget wins on Gemini 2.5" do
      {:ok, request} =
        Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hi",
          provider_options: [reasoning_effort: :high, google_thinking_budget: 2048]
        )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
      assert body["generationConfig"]["thinkingConfig"]["thinkingBudget"] == 2048
    end

    test "a zero thinking budget is replaced by the effort budget on Gemini 2.5" do
      {:ok, request} =
        Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hi",
          provider_options: [reasoning_effort: :low, google_thinking_budget: 0]
        )

      body = request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
      assert body["generationConfig"]["thinkingConfig"]["thinkingBudget"] > 0
    end
  end

  describe "attach_stream/4 errors" do
    test "an empty API key is returned as a parameter error" do
      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")

      assert {:error, %Parameter{parameter: parameter}} =
               Google.attach_stream(model, context_fixture(), [api_key: ""], nil)

      assert parameter == "GOOGLE_API_KEY was found but is empty"
    end

    test "other build failures are wrapped as request errors" do
      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")

      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               Google.attach_stream(
                 model,
                 context_fixture(),
                 [api_key: "key", google_thinking_budget: 100, google_thinking_level: :low],
                 nil
               )

      assert reason =~ "Failed to build Google stream request"
    end
  end

  test "credential_missing?/1 matches only the missing API key error" do
    assert Google.credential_missing?(
             Parameter.exception(
               parameter:
                 ":api_key option, config :google_api_key, or GOOGLE_API_KEY env var (.env via dotenvy)"
             )
           )

    refute Google.credential_missing?(Parameter.exception(parameter: "temperature"))
    refute Google.credential_missing?(RuntimeError.exception("boom"))
  end
end
