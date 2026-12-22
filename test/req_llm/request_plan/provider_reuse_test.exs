defmodule ReqLLM.RequestPlan.ProviderReuseTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.CallTrace
  alias ReqLLM.Test.ProviderRegistration

  defmodule Provider do
    use ReqLLM.Provider,
      id: :reuse_probe,
      default_base_url: "https://probe.example"

    @impl true
    def prepare_request(operation, _model, _input, _opts), do: {:error, {:prepared, operation}}
  end

  @model %{provider: :reuse_probe, id: "probe", capabilities: %{embeddings: true, rerank: true}}

  defmodule NamedKeyProvider do
    use ReqLLM.Provider, id: :reuse_probe, default_base_url: "https://probe.example"

    @impl true
    def default_env_key do
      send(self(), :checked_provider_key)
      "PROBE_CUSTOM_KEY"
    end
  end

  test "a provider without a key callback needs one lookup and a replacement takes effect immediately" do
    ProviderRegistration.register_provider(Provider)

    {name, calls} =
      CallTrace.calls([{ReqLLM.Providers, :get, 1}], fn ->
        ReqLLM.Keys.env_var_name(:reuse_probe)
      end)

    assert name == "REUSE_PROBE_API_KEY"
    assert CallTrace.calls_to(calls, ReqLLM.Providers, :get) == [[:reuse_probe]]

    ProviderRegistration.register_provider(NamedKeyProvider)
    assert ReqLLM.Keys.env_var_name(:reuse_probe) == "PROBE_CUSTOM_KEY"
    assert_received :checked_provider_key
    refute_received :checked_provider_key
  end

  test "single and batch embeddings use the provider selected during validation" do
    ProviderRegistration.register_provider(Provider)

    for input <- ["one", ["one", "two"]] do
      assert_one_lookup(:reuse_probe, :embedding, fn -> ReqLLM.embed(@model, input) end)
    end
  end

  test "reranking reuses dispatch for a model struct and a full spec" do
    ProviderRegistration.register_provider(Provider)

    for model <- [@model, ReqLLM.model!(@model)] do
      assert_one_lookup(:reuse_probe, :rerank, fn ->
        ReqLLM.rerank(model, query: "q", documents: ["a", "b"])
      end)
    end
  end

  defmodule Vertex do
    use ReqLLM.Provider, id: :google_vertex, default_base_url: "https://probe.example"

    @impl true
    defdelegate prepare_request(operation, model, input, opts), to: Provider
  end

  test "OCR passes the validated provider to the request plan" do
    ProviderRegistration.register_provider(Vertex)
    model = %{provider: :google_vertex, id: "mistral-ocr-2505"}
    assert_one_lookup(:google_vertex, :ocr, fn -> ReqLLM.ocr(model, "document") end)
  end

  defmodule Minimax do
    use ReqLLM.Provider, id: :minimax, default_base_url: "https://probe.example"

    @impl true
    defdelegate prepare_request(operation, model, input, opts), to: Provider
  end

  test "video operations and the polling loop retain the provider selected for the task" do
    ProviderRegistration.register_provider(Minimax)
    model = %{provider: :minimax, id: "MiniMax-H3-custom", capabilities: %{video: true}}

    for {operation, run} <- [
          video: fn -> ReqLLM.generate_video(model, prompt: "a cat") end,
          video_query: fn -> ReqLLM.query_video(model, "task") end,
          video_query: fn -> ReqLLM.wait_video(model, "task") end,
          video_upload: fn -> ReqLLM.upload_video_file(model, "bytes") end,
          video_retrieve: fn -> ReqLLM.retrieve_video_file(model, 42) end
        ] do
      assert_one_lookup(:minimax, operation, run)
    end
  end

  defp assert_one_lookup(provider, operation, fun) do
    {result, calls} = CallTrace.calls([{ReqLLM.Providers, :get, 1}], fun)
    assert result == {:error, {:prepared, operation}}
    assert CallTrace.calls_to(calls, ReqLLM.Providers, :get) == [[provider]]
  end
end
