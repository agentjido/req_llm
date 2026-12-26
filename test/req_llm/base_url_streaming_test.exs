defmodule ReqLLM.BaseURLStreamingTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context

  setup do
    ReqLLM.TestSupport.FakeKeys.install!()

    # Save original config and restore after each test
    original_env = Application.get_all_env(:req_llm)

    on_exit(fn ->
      :req_llm
      |> Application.get_all_env()
      |> Keyword.keys()
      |> Enum.each(&Application.delete_env(:req_llm, &1))

      Application.put_all_env([{:req_llm, original_env}])
    end)

    :ok
  end

  describe "base_url precedence across providers" do
    setup do
      google_path = ~r/^\/models\/gemini-2.0-flash-exp:streamGenerateContent/

      providers = [
        %{
          provider: ReqLLM.Providers.OpenAI.ChatAPI,
          app: :openai,
          spec: "openai:gpt-4o-mini",
          path: "/chat/completions",
          default_host: "api.openai.com",
          default_path: "/v1/chat/completions"
        },
        %{
          provider: ReqLLM.Providers.Anthropic,
          app: :anthropic,
          spec: %{provider: :anthropic, id: "claude-3-haiku"},
          path: "/v1/messages",
          default_host: "api.anthropic.com",
          default_path: "/v1/messages"
        },
        %{
          provider: ReqLLM.Providers.OpenRouter,
          app: :openrouter,
          spec: "openrouter:anthropic/claude-3-haiku",
          path: "/chat/completions",
          default_host: "openrouter.ai",
          default_path: "/api/v1/chat/completions"
        },
        %{
          provider: ReqLLM.Providers.Google,
          app: :google,
          spec: "google:gemini-2.0-flash-exp",
          path: google_path,
          default_host: "generativelanguage.googleapis.com",
          default_path: ~r/^\/v1beta\/models\/gemini-2.0-flash-exp:streamGenerateContent/
        }
      ]

      {:ok, providers: providers, context: Context.new([Context.user("test")])}
    end

    test "opts[:base_url] takes precedence over app config", %{
      providers: providers,
      context: context
    } do
      for row <- providers do
        Application.put_env(:req_llm, row.app, base_url: "https://config.example.com")

        assert_stream_url(
          row,
          context,
          [base_url: "https://opts.example.com"],
          "opts.example.com",
          row.path
        )
      end
    end

    test "app config is used when opts[:base_url] not provided", %{
      providers: providers,
      context: context
    } do
      for row <- providers do
        Application.put_env(:req_llm, row.app, base_url: "https://config.example.com")

        assert_stream_url(row, context, [], "config.example.com", row.path)
      end
    end

    test "fallback to provider default when neither opts nor app config set", %{
      providers: providers,
      context: context
    } do
      for row <- providers do
        Application.delete_env(:req_llm, row.app)

        assert_stream_url(row, context, [], row.default_host, row.default_path)
      end
    end
  end

  describe "OpenAI ChatAPI base_url precedence" do
    setup do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      context = Context.new([Context.user("test")])
      {:ok, model: model, context: context}
    end

    test "model base_url is used for streaming when present", %{model: model, context: context} do
      Application.delete_env(:req_llm, :openai)

      model = %{model | base_url: "https://model.example.com/v1"}
      opts = [api_key: "test-openai"]

      {:ok, finch_request} =
        ReqLLM.Providers.OpenAI.ChatAPI.attach_stream(model, context, opts, nil)

      assert finch_request.scheme == :https
      assert finch_request.host == "model.example.com"
      assert finch_request.path == "/v1/chat/completions"
    end
  end

  describe "Google base_url precedence" do
    setup do
      {:ok, model} = ReqLLM.model("google:gemini-2.0-flash-exp")
      context = Context.new([Context.user("test")])
      {:ok, model: model, context: context}
    end

    test "v1beta selected when grounding is enabled without explicit version", %{
      model: model,
      context: context
    } do
      Application.delete_env(:req_llm, :google)

      opts = [
        api_key: "[REDACTED:api-key]",
        provider_options: [google_grounding: %{enable: true}]
      ]

      {:ok, finch_request} = ReqLLM.Providers.Google.attach_stream(model, context, opts, nil)

      assert finch_request.scheme == :https
      assert finch_request.host == "generativelanguage.googleapis.com"

      assert finch_request.path =~
               ~r/^\/v1beta\/models\/gemini-2.0-flash-exp:streamGenerateContent/
    end

    test "v1beta selected when explicitly set in provider_options", %{
      model: model,
      context: context
    } do
      Application.delete_env(:req_llm, :google)

      opts = [api_key: "[REDACTED:api-key]", provider_options: [google_api_version: "v1beta"]]

      {:ok, finch_request} = ReqLLM.Providers.Google.attach_stream(model, context, opts, nil)

      assert finch_request.scheme == :https
      assert finch_request.host == "generativelanguage.googleapis.com"

      assert finch_request.path =~
               ~r/^\/v1beta\/models\/gemini-2.0-flash-exp:streamGenerateContent/
    end

    test "opts[:base_url] overrides v1beta selection from grounding", %{
      model: model,
      context: context
    } do
      Application.delete_env(:req_llm, :google)

      opts = [
        api_key: "[REDACTED:api-key]",
        base_url: "https://custom.example.com/v1",
        provider_options: [google_grounding: %{enable: true}]
      ]

      {:ok, finch_request} = ReqLLM.Providers.Google.attach_stream(model, context, opts, nil)

      assert finch_request.scheme == :https
      assert finch_request.host == "custom.example.com"
      assert finch_request.path =~ ~r/^\/v1\/models\/gemini-2.0-flash-exp:streamGenerateContent/
    end
  end

  describe "edge cases and validation" do
    test "handles base_url with trailing slash correctly for OpenAI" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      context = Context.new([Context.user("test")])
      opts = [api_key: "[REDACTED:api-key]", base_url: "https://example.com"]

      {:ok, finch_request} =
        ReqLLM.Providers.OpenAI.ChatAPI.attach_stream(model, context, opts, nil)

      assert finch_request.host == "example.com"
      assert finch_request.path == "/chat/completions"
    end

    test "handles base_url without scheme for Anthropic" do
      {:ok, model} = ReqLLM.model(%{provider: :anthropic, id: "claude-3-haiku"})
      context = Context.new([Context.user("test")])
      opts = [api_key: "[REDACTED:api-key]", base_url: "http://example.com"]

      {:ok, finch_request} =
        ReqLLM.Providers.Anthropic.attach_stream(model, context, opts, nil)

      assert finch_request.scheme == :http
      assert finch_request.host == "example.com"
    end

    test "constructed request includes proper headers and body" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      context = Context.new([Context.user("hello")])
      opts = [api_key: "[REDACTED:api-key]", base_url: "https://custom.example.com"]

      {:ok, finch_request} =
        ReqLLM.Providers.OpenAI.ChatAPI.attach_stream(model, context, opts, nil)

      assert finch_request.method == "POST"
      headers = finch_request.headers
      header_names = Enum.map(headers, fn {k, _v} -> String.downcase(k) end)
      assert "accept" in header_names
      assert "content-type" in header_names
      assert "authorization" in header_names

      {_, accept_value} = Enum.find(headers, fn {k, _v} -> String.downcase(k) == "accept" end)
      assert accept_value == "text/event-stream"

      assert is_binary(finch_request.body)
      assert {:ok, body_map} = Jason.decode(finch_request.body)
      assert body_map["stream"] == true
      assert body_map["model"] == "gpt-4o-mini"
    end

    test "constructed request includes custom headers from map req_http_options" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      context = Context.new([Context.user("hello")])

      opts = [
        api_key: "[REDACTED:api-key]",
        req_http_options: %{headers: [{"X-Test-Header", "present"}]}
      ]

      {:ok, finch_request} =
        ReqLLM.Providers.OpenAI.ChatAPI.attach_stream(model, context, opts, nil)

      assert {"X-Test-Header", "present"} in finch_request.headers
    end
  end

  test "call, model, application, registry, and default URLs use one order" do
    providers = [
      ReqLLM.Providers.Deepseek,
      ReqLLM.Providers.Groq,
      ReqLLM.Providers.Mistral,
      ReqLLM.Providers.Minimax,
      ReqLLM.Providers.ZaiCodingPlan,
      ReqLLM.Providers.Cerebras
    ]

    context = Context.new([Context.user("probe")])

    for provider <- providers do
      model = %LLMDB.Model{
        provider: provider.provider_id(),
        id: "probe",
        base_url: "https://model.example.com/v1"
      }

      Application.put_env(:req_llm, model.provider, base_url: "https://config.example.com/v1")

      for {model, options, expected} <- [
            {model, [base_url: "https://call.example.com/v1"], "https://call.example.com/v1"},
            {model, [], "https://model.example.com/v1"},
            {%{model | base_url: nil}, [], "https://config.example.com/v1"}
          ] do
        opts = [api_key: "probe"] ++ options
        assert ReqLLM.Provider.Options.effective_base_url(provider, model, opts) == expected
        assert {:ok, prepared} = provider.prepare_request(:chat, model, context, opts)
        assert prepared.options[:base_url] == expected
        assert {:ok, streamed} = provider.attach_stream(model, context, opts, ReqLLM.Finch)
        assert streamed.host == URI.parse(expected).host
      end

      Application.delete_env(:req_llm, model.provider)
      model = %{model | base_url: nil}
      {:ok, registry} = LLMDB.provider(model.provider)
      expected = registry.base_url || provider.default_base_url()

      assert ReqLLM.Provider.Options.effective_base_url(provider, model, []) == expected
      assert {:ok, prepared} = provider.prepare_request(:chat, model, context, api_key: "probe")
      assert prepared.options[:base_url] == expected

      assert {:ok, streamed} =
               provider.attach_stream(model, context, [api_key: "probe"], ReqLLM.Finch)

      assert streamed.host == URI.parse(expected).host
    end

    model = %LLMDB.Model{provider: :uncataloged_provider, id: "probe"}

    assert ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.Cerebras, model, []) ==
             ReqLLM.Providers.Cerebras.default_base_url()
  end

  defp assert_stream_url(row, context, options, expected_host, expected_path) do
    {:ok, model} = ReqLLM.model(row.spec)
    opts = [api_key: "test-key"] ++ options

    {:ok, finch_request} = row.provider.attach_stream(model, context, opts, nil)

    assert finch_request.scheme == :https, "scheme for #{row.app}"
    assert finch_request.host == expected_host, "host for #{row.app}"
    assert_path(finch_request.path, expected_path, "path for #{row.app}")
  end

  defp assert_path(path, %Regex{} = expected, message), do: assert(path =~ expected, message)
  defp assert_path(path, expected, message), do: assert(path == expected, message)
end
