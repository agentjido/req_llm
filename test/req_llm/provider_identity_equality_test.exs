defmodule ReqLLM.ProviderIdentityEqualityTest do
  @moduledoc """
  Proves that the core sites that branched on a provider atom give the same
  answers after the first-party provider modules state those facts in internal
  `resolved_*` declarations.

  Each `Old*` module below is a verbatim copy of the branch as it was before
  the move. Each group compares the old branch with the new path for every
  catalog model, for inline models that reach each old clause, for an unknown
  provider atom, and for a third-party provider module defined here.

  Public entry points are compared directly. Private sites are compared through
  a copy of their new body, which asks `ReqLLM.Provider.Declarations` exactly as
  the core module does.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Declarations

  @third_party_id :provider_identity_third_party
  @unknown_id :provider_identity_unknown

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :provider_identity_third_party,
      default_base_url: "https://third-party.provider-identity.example/v1"
  end

  defmodule OverridingProvider do
    use ReqLLM.Provider,
      id: :openai,
      default_base_url: "https://overriding.provider-identity.example/v1"
  end

  defmodule IdlessProvider do
    def default_base_url, do: "https://idless.provider-identity.example/v1"
  end

  defmodule OldReasoning do
    @budget_ignored_providers %{
      openai: "OpenAI",
      openrouter: "OpenRouter",
      groq: "Groq",
      xai: "xAI"
    }

    @google_thinking_levels [:minimal, :low, :medium, :high, :xhigh]

    def advisories(provider_module, model, canonical_opts, translated_opts) do
      provider = provider_id(provider_module, model)

      [
        ignored_budget_advisory(provider, canonical_opts, translated_opts),
        google_effort_advisory(provider, canonical_opts, translated_opts)
      ]
      |> Enum.reject(&is_nil/1)
    end

    defp provider_id(provider_module, model) do
      if function_exported?(provider_module, :provider_id, 0) do
        provider_module.provider_id()
      else
        model.provider
      end
    end

    defp ignored_budget_advisory(provider, canonical_opts, translated_opts) do
      case Keyword.fetch(canonical_opts, :reasoning_token_budget) do
        {:ok, budget} ->
          if !budget_consumed?(provider, budget, translated_opts), do: ignored_budget(provider)

        :error ->
          nil
      end
    end

    defp ignored_budget(provider) when is_map_key(@budget_ignored_providers, provider) do
      provider_name = Map.fetch!(@budget_ignored_providers, provider)

      %{
        kind: :ignored,
        option: :reasoning_token_budget,
        message:
          ":reasoning_token_budget is not supported by #{provider_name} effort controls and was ignored"
      }
    end

    defp ignored_budget(:anthropic) do
      %{
        kind: :ignored,
        option: :reasoning_token_budget,
        message:
          ":reasoning_token_budget was ignored because the Anthropic request did not enable budget-based thinking"
      }
    end

    defp ignored_budget(_provider), do: nil

    defp budget_consumed?(provider, _budget, _translated_opts)
         when provider in [:openai, :openrouter, :groq, :xai],
         do: false

    defp budget_consumed?(:anthropic, budget, translated_opts) do
      case Keyword.get(translated_opts, :thinking) do
        %{budget_tokens: ^budget} -> true
        %{"budget_tokens" => ^budget} -> true
        _ -> false
      end
    end

    defp budget_consumed?(_provider, _budget, _translated_opts), do: true

    defp google_effort_advisory(provider, canonical_opts, translated_opts)
         when provider in [:google, :google_vertex] do
      effort =
        canonical_opts
        |> Keyword.get(:reasoning_effort)
        |> ReqLLM.Provider.Reasoning.normalize_effort()

      level =
        translated_opts
        |> Keyword.get(:google_thinking_level)
        |> ReqLLM.Provider.Reasoning.normalize_effort()

      case {effort, level} do
        {:none, level} when level in @google_thinking_levels ->
          %{
            kind: :lossy,
            option: :reasoning_effort,
            message:
              ":reasoning_effort :none has no exact Gemini thinking-level mapping and was translated to #{inspect(level)}"
          }

        {effort, level}
        when effort in [:minimal, :low, :medium, :high, :xhigh, :max] and
               level in @google_thinking_levels and effort != level ->
          %{
            kind: :clamped,
            option: :reasoning_effort,
            message:
              ":reasoning_effort #{inspect(effort)} was clamped to Gemini thinking level #{inspect(level)}"
          }

        _ ->
          nil
      end
    end

    defp google_effort_advisory(_provider, _canonical_opts, _translated_opts), do: nil
  end

  defmodule OldPricing do
    def pricing_context(req, body, %LLMDB.Model{provider: :openai}) do
      metadata =
        case body do
          %ReqLLM.Response{provider_meta: meta} -> meta
          data when is_map(data) -> data
          _ -> nil
        end

      ReqLLM.PricingContext.from_openai(
        req.url,
        metadata,
        req.private[:req_llm_pricing_context]
      )
    end

    def pricing_context(req, body, %LLMDB.Model{provider: :anthropic}) do
      metadata =
        case body do
          %ReqLLM.Response{provider_meta: meta} -> meta
          %{"usage" => usage} -> usage
          _ -> nil
        end

      ReqLLM.PricingContext.from_anthropic(
        req.url,
        metadata,
        req.private[:req_llm_pricing_context],
        req.body || req.options[:json]
      )
    end

    def pricing_context(req, _body, _model), do: req.private[:req_llm_pricing_context]

    def stream_pricing_context(metadata, state) do
      case state.model.provider do
        :openai ->
          ReqLLM.PricingContext.from_openai(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context
          )

        :anthropic ->
          ReqLLM.PricingContext.from_anthropic(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context,
            state.canonical_json
          )

        _ ->
          state.pricing_context
      end
    end

    def pricing_fact_keys(:openai), do: [:service_tier]
    def pricing_fact_keys(:anthropic), do: [:service_tier, :inference_geo, :speed]
    def pricing_fact_keys(_provider), do: []

    def merges_provider_metadata?(state), do: state.model.provider in [:openai, :anthropic]
  end

  defmodule NewPricing do
    def pricing_context(req, body, %LLMDB.Model{provider: provider}) do
      case Declarations.first_party(provider, :resolved_pricing_context, 4) do
        {:ok, provider_module} ->
          provider_module.resolved_pricing_context(
            req.url,
            provider_module.resolved_pricing_metadata(body),
            req.private[:req_llm_pricing_context],
            req.body || req.options[:json]
          )

        :error ->
          req.private[:req_llm_pricing_context]
      end
    end

    def stream_pricing_context(metadata, state) do
      case Declarations.first_party(state.model.provider, :resolved_pricing_context, 4) do
        {:ok, provider_module} ->
          provider_module.resolved_pricing_context(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context,
            state.canonical_json
          )

        :error ->
          state.pricing_context
      end
    end

    def pricing_fact_keys(provider) do
      case pricing_facts_module(provider) do
        {:ok, provider_module} -> provider_module.resolved_pricing_fact_keys()
        :error -> []
      end
    end

    def merges_provider_metadata?(state),
      do: match?({:ok, _}, pricing_facts_module(state.model.provider))

    defp pricing_facts_module(provider),
      do: Declarations.first_party(provider, :resolved_pricing_fact_keys, 0)
  end

  defmodule OldJsonMode do
    def fixture_json_mode?(state, canonical_json) do
      is_google = state.model.provider == :google

      is_google and
        get_in(canonical_json, ["generationConfig", "responseMimeType"]) == "application/json"
    end

    def object_json_mode?(%LLMDB.Model{provider: :google}, canonical_json) do
      get_in(canonical_json, ["generationConfig", "responseMimeType"]) == "application/json"
    end

    def object_json_mode?(_model, _canonical_json), do: false
  end

  defmodule NewJsonMode do
    def fixture_json_mode?(state, canonical_json),
      do: declared_object_json_mode?(state.model.provider, canonical_json)

    def object_json_mode?(%LLMDB.Model{provider: provider}, canonical_json),
      do: declared_object_json_mode?(provider, canonical_json)

    defp declared_object_json_mode?(provider, canonical_json) do
      case Declarations.first_party(provider, :resolved_object_json_mode?, 1) do
        {:ok, provider_module} -> provider_module.resolved_object_json_mode?(canonical_json)
        :error -> false
      end
    end
  end

  defmodule OldRerank do
    alias LLMDB.Model

    def rerank_capable_model?(%Model{} = model) do
      model_id = to_string(model.provider_model_id || model.id || "")
      capabilities = model.capabilities || %{}

      (model.provider == :cohere and String.contains?(model_id, "rerank")) or
        rerank_enabled?(capabilities)
    end

    defp rerank_enabled?(capabilities) when is_map(capabilities) do
      case capabilities[:rerank] do
        true -> true
        %{enabled: true} -> true
        _ -> false
      end
    end

    defp rerank_enabled?(_), do: false
  end

  defmodule NewRerank do
    alias LLMDB.Model

    def rerank_capable_model?(%Model{} = model) do
      model_id = to_string(model.provider_model_id || model.id || "")
      capabilities = model.capabilities || %{}

      declared_rerank_model?(model.provider, model_id) or rerank_enabled?(capabilities)
    end

    defp declared_rerank_model?(provider, model_id) do
      case Declarations.first_party(provider, :resolved_rerank_model?, 1) do
        {:ok, provider_module} -> provider_module.resolved_rerank_model?(model_id)
        :error -> false
      end
    end

    defp rerank_enabled?(capabilities) when is_map(capabilities) do
      case capabilities[:rerank] do
        true -> true
        %{enabled: true} -> true
        _ -> false
      end
    end

    defp rerank_enabled?(_), do: false
  end

  defmodule OldOCR do
    alias LLMDB.Model

    def ocr_capable_model?(%Model{provider: :google_vertex} = model) do
      model_id = to_string(model.provider_model_id || model.id || "")
      family = model.family || get_extra_family(model.extra)

      String.starts_with?(model_id, "mistral-ocr-") or
        ocr_enabled?(model.capabilities) or
        family == "mistral-ocr"
    end

    def ocr_capable_model?(_), do: false

    defp ocr_enabled?(capabilities) when is_map(capabilities) do
      case capabilities[:ocr] do
        true -> true
        %{enabled: true} -> true
        _ -> false
      end
    end

    defp ocr_enabled?(_), do: false

    defp get_extra_family(extra) when is_map(extra), do: extra[:family]
    defp get_extra_family(_), do: nil
  end

  defmodule OldBaseURL do
    def base_url_from_provider_metadata(provider) do
      case LLMDB.provider(provider) do
        {:ok, %{base_url: "https://api.uberllm.dev/v1"}} when provider == :uberllm ->
          nil

        {:ok, provider_data} ->
          provider_data.base_url

        {:error, _} ->
          nil
      end
    end

    def base_url_from_application_config(provider_id) do
      config = Application.get_env(:req_llm, provider_id, [])
      config_value(config, :base_url)
    end

    defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)

    defp config_value(config, key) when is_map(config) do
      Map.get(config, key) || Map.get(config, Atom.to_string(key))
    end

    defp config_value(_config, _key), do: nil
  end

  defmodule OldImages do
    @image_streaming_providers [:openai, :azure]

    def streaming_model?(%LLMDB.Model{provider: provider} = model) do
      provider in @image_streaming_providers and
        ReqLLM.Images.OpenAICompatible.gpt_image_model?(model)
    end
  end

  defmodule NewImages do
    def streaming_model?(%LLMDB.Model{provider: provider} = model) do
      image_streaming_provider?(provider) and
        ReqLLM.Images.OpenAICompatible.gpt_image_model?(model)
    end

    defp image_streaming_provider?(provider) do
      case Declarations.first_party(provider, :resolved_image_streaming?, 0) do
        {:ok, provider_module} -> provider_module.resolved_image_streaming?()
        :error -> false
      end
    end
  end

  defmodule OldAuth do
    def resolve_anonymous(%LLMDB.Model{provider: provider}, opts),
      do: resolve_anonymous(provider, opts)

    def resolve_anonymous(:openai, opts) do
      http_opts = get_option(opts, :req_http_options) || []

      if authenticated_http_options?(opts) or authenticated_http_options?(http_opts) do
        {:error,
         "Anonymous authentication cannot include HTTP authentication options or Authorization headers"}
      else
        {:ok, :none}
      end
    end

    def resolve_anonymous(_provider, _opts),
      do: {:error, "Anonymous authentication is supported only by the OpenAI provider"}

    defp authenticated_http_options?(opts) do
      get_option(opts, :auth) != nil or authorization_headers?(get_option(opts, :headers))
    end

    defp authorization_headers?(nil), do: false

    defp authorization_headers?(headers) when is_list(headers) or is_map(headers) do
      Enum.any?(headers, fn
        {name, _value} when is_binary(name) or is_atom(name) ->
          String.downcase(to_string(name)) == "authorization"

        _ ->
          true
      end)
    end

    defp authorization_headers?(_), do: true

    defp get_option(opts, key) when is_list(opts), do: Keyword.get(opts, key)

    defp get_option(opts, key) when is_map(opts) do
      Map.get(opts, key) || Map.get(opts, Atom.to_string(key))
    end

    defp get_option(_opts, _key), do: nil
  end

  setup_all do
    catalog = LLMDB.models()
    normalized = for model <- catalog, {:ok, model} <- [ReqLLM.model(model)], do: model
    %{models: catalog ++ normalized ++ inline_models()}
  end

  describe "catalog coverage" do
    test "covers the catalog and every declaring provider", %{models: models} do
      providers = models |> Enum.map(& &1.provider) |> Enum.uniq()

      assert length(models) > 1_000
      assert length(providers) > 20

      for provider <-
            [:openai, :anthropic, :openrouter, :groq, :xai, :google, :google_vertex] ++
              [:cohere, :uberllm, :azure, @third_party_id, @unknown_id] do
        assert provider in providers
      end
    end
  end

  describe "reasoning advisories" do
    test "equal the old provider branches", %{models: models} do
      option_pairs =
        for canonical <- canonical_reasoning_opts(),
            translated <- translated_reasoning_opts(),
            do: {canonical, translated}

      mismatches =
        for model <- models,
            provider_module <- advisory_modules(model),
            {canonical, translated} <- option_pairs,
            ReqLLM.Provider.Reasoning.advisories(provider_module, model, canonical, translated) !=
              OldReasoning.advisories(provider_module, model, canonical, translated),
            do: {model.provider, model.id, provider_module, canonical, translated}

      assert mismatches == []
    end

    test "reach each old clause" do
      model = LLMDB.Model.new!(%{provider: :openai, id: "gpt-5"})

      kinds =
        for provider <- [:openai, :anthropic, :google, :google_vertex, :groq],
            {canonical, translated} <- [
              {[reasoning_token_budget: 10], []},
              {[reasoning_effort: :none], [google_thinking_level: :low]},
              {[reasoning_effort: :high], [google_thinking_level: :low]}
            ],
            advisory <-
              ReqLLM.Provider.Reasoning.advisories(
                IdlessProvider,
                %{model | provider: provider},
                canonical,
                translated
              ),
            uniq: true,
            do: {provider, advisory.kind}

      assert Enum.sort(kinds) ==
               Enum.sort([
                 {:openai, :ignored},
                 {:anthropic, :ignored},
                 {:groq, :ignored},
                 {:google, :lossy},
                 {:google, :clamped},
                 {:google_vertex, :lossy},
                 {:google_vertex, :clamped}
               ])
    end

    test "a custom module registered under a first-party id keeps the first-party answer" do
      model = LLMDB.Model.new!(%{provider: @third_party_id, id: "model"})
      canonical = [reasoning_token_budget: 10]

      assert ReqLLM.Provider.Reasoning.advisories(OverridingProvider, model, canonical, []) ==
               OldReasoning.advisories(OverridingProvider, model, canonical, [])

      assert [%{kind: :ignored}] =
               ReqLLM.Provider.Reasoning.advisories(OverridingProvider, model, canonical, [])

      assert ReqLLM.Provider.Reasoning.advisories(ThirdPartyProvider, model, canonical, []) == []
    end
  end

  describe "pricing facts" do
    test "the buffered pricing context equals the old provider branches", %{models: models} do
      mismatches =
        for model <- models,
            req <- pricing_requests(),
            body <- pricing_bodies(),
            OldPricing.pricing_context(req, body, model) !=
              NewPricing.pricing_context(req, body, model),
            do: {model.provider, model.id, body}

      assert mismatches == []
    end

    test "the streamed pricing context and metadata merge equal the old provider branches",
         %{models: models} do
      mismatches =
        for model <- models,
            state <- stream_states(model),
            metadata <- stream_metadata(),
            old_stream_pricing(metadata, state) != new_stream_pricing(metadata, state),
            do: {model.provider, model.id, metadata}

      assert mismatches == []
    end

    test "the old provider branches are reached" do
      req = hd(pricing_requests())

      for provider <- [:openai, :anthropic] do
        model = LLMDB.Model.new!(%{provider: provider, id: "model"})
        assert NewPricing.pricing_fact_keys(provider) != []

        assert NewPricing.pricing_context(req, nil, model) ==
                 OldPricing.pricing_context(req, nil, model)
      end
    end
  end

  describe "object JSON mode" do
    test "equals the old provider branches", %{models: models} do
      mismatches =
        for model <- models,
            canonical_json <- canonical_json_values(),
            state <- [%{model: model}],
            {OldJsonMode.fixture_json_mode?(state, canonical_json),
             OldJsonMode.object_json_mode?(model, canonical_json)} !=
              {NewJsonMode.fixture_json_mode?(state, canonical_json),
               NewJsonMode.object_json_mode?(model, canonical_json)},
            do: {model.provider, model.id, canonical_json}

      assert mismatches == []

      mismatches =
        for model <- [%{provider: :google}, %{provider: @unknown_id}],
            canonical_json <- canonical_json_values(),
            state <- [%{model: model}],
            OldJsonMode.fixture_json_mode?(state, canonical_json) !=
              NewJsonMode.fixture_json_mode?(state, canonical_json),
            do: {model.provider, canonical_json}

      assert mismatches == []

      google = LLMDB.Model.new!(%{provider: :google, id: "gemini-2.5-pro"})
      json = %{"generationConfig" => %{"responseMimeType" => "application/json"}}
      assert NewJsonMode.object_json_mode?(google, json)
      assert NewJsonMode.fixture_json_mode?(%{model: %{provider: :google}}, json)
    end
  end

  describe "rerank capability" do
    test "equals the old provider branch", %{models: models} do
      mismatches =
        for model <- models,
            OldRerank.rerank_capable_model?(model) != NewRerank.rerank_capable_model?(model),
            do: {model.provider, model.id}

      assert mismatches == []

      assert NewRerank.rerank_capable_model?(
               LLMDB.Model.new!(%{provider: :cohere, id: "rerank-v3.5"})
             )

      refute NewRerank.rerank_capable_model?(
               LLMDB.Model.new!(%{provider: @third_party_id, id: "rerank-v3.5"})
             )
    end
  end

  describe "OCR capability" do
    test "ReqLLM.OCR.ocr_capable_model?/1 equals the old provider branch", %{models: models} do
      mismatches =
        for model <- models ++ [nil, %{provider: :google_vertex, id: "mistral-ocr-2505"}],
            OldOCR.ocr_capable_model?(model) != ReqLLM.OCR.ocr_capable_model?(model),
            do: model

      assert mismatches == []

      assert ReqLLM.OCR.ocr_capable_model?(
               LLMDB.Model.new!(%{provider: :google_vertex, id: "mistral-ocr-2505"})
             )
    end
  end

  describe "catalog base URL" do
    test "ReqLLM.Provider.Options.effective_base_url/3 equals the old provider branch",
         %{models: models} do
      mismatches =
        for catalog_model <- models,
            model <- [%{catalog_model | base_url: nil}],
            {new, old} <- [
              {ReqLLM.Provider.Options.effective_base_url(IdlessProvider, model, []),
               old_effective_base_url(model)}
            ],
            new != old,
            do: {model.provider, model.id, new, old}

      assert mismatches == []
    end
  end

  describe "image streaming" do
    test "equals the old provider list", %{models: models} do
      mismatches =
        for model <- models,
            OldImages.streaming_model?(model) != NewImages.streaming_model?(model),
            do: {model.provider, model.id}

      assert mismatches == []

      for provider <- [:openai, :azure] do
        assert NewImages.streaming_model?(
                 LLMDB.Model.new!(%{provider: provider, id: "gpt-image-1"})
               )
      end
    end
  end

  describe "anonymous authentication" do
    test "ReqLLM.Auth.resolve/2 equals the old provider branch", %{models: models} do
      providers = models |> Enum.map(& &1.provider) |> Enum.uniq()

      inputs =
        Enum.uniq_by(models, & &1.provider) ++
          providers ++ [ThirdPartyProvider, ReqLLM.Providers.OpenAI, "openai", nil]

      mismatches =
        for input <- inputs,
            opts <- anonymous_auth_opts(),
            {new, old} <- [
              {ReqLLM.Auth.resolve(input, opts), OldAuth.resolve_anonymous(input, opts)}
            ],
            new != old,
            do: {input, opts, new, old}

      assert mismatches == []
      assert {:ok, :none} = ReqLLM.Auth.resolve(:openai, auth_mode: :none)
    end
  end

  describe "declarations" do
    @declarations %{
      {:resolved_reasoning_advisory_rules, 0} => [
        :anthropic,
        :google,
        :google_vertex,
        :groq,
        :openai,
        :openrouter,
        :xai
      ],
      {:resolved_pricing_fact_keys, 0} => [:anthropic, :openai],
      {:resolved_pricing_metadata, 1} => [:anthropic, :openai],
      {:resolved_pricing_context, 4} => [:anthropic, :openai],
      {:resolved_object_json_mode?, 1} => [:google],
      {:resolved_rerank_model?, 1} => [:cohere],
      {:resolved_ocr_host?, 0} => [:google_vertex],
      {:resolved_ignored_catalog_base_url, 0} => [:uberllm],
      {:resolved_image_streaming?, 0} => [:azure, :openai],
      {:resolved_anonymous_auth?, 0} => [:openai]
    }

    test "exactly the first-party modules with a non-default answer declare each fact" do
      {:ok, modules} = :application.get_key(:req_llm, :modules)

      for {{name, arity}, providers} <- @declarations do
        declaring =
          for module <- modules,
              Code.ensure_loaded?(module),
              function_exported?(module, name, arity),
              do: module.provider_id()

        assert Enum.sort(declaring) == providers

        for provider <- providers do
          assert {:ok, module} = Declarations.first_party(provider, name, arity)
          assert {:ok, ^module} = ReqLLM.provider(provider)
        end
      end
    end

    test "a third-party provider module gains no declaration" do
      exported = ThirdPartyProvider.__info__(:functions)

      assert Enum.filter(exported, fn {name, _arity} ->
               String.starts_with?(Atom.to_string(name), "resolved_")
             end) == []

      for {{name, arity}, _providers} <- @declarations do
        assert Declarations.first_party(@third_party_id, name, arity) == :error
      end
    end

    test "registering a custom module under a first-party id does not change the lookup" do
      saved = :persistent_term.get(:req_llm_providers)
      on_exit(fn -> :persistent_term.put(:req_llm_providers, saved) end)

      assert {:ok, :openai} = ReqLLM.Providers.register(OverridingProvider)

      assert Declarations.first_party(:openai, :resolved_anonymous_auth?, 0) ==
               {:ok, ReqLLM.Providers.OpenAI}

      assert {:ok, :none} = ReqLLM.Auth.resolve(:openai, auth_mode: :none)
      assert {:ok, @third_party_id} = ReqLLM.Providers.register(ThirdPartyProvider)

      assert ReqLLM.Auth.resolve(@third_party_id, auth_mode: :none) ==
               OldAuth.resolve_anonymous(@third_party_id, auth_mode: :none)
    end
  end

  describe "provider identity guard" do
    @cleaned_files [
      "lib/req_llm/auth.ex",
      "lib/req_llm/images.ex",
      "lib/req_llm/ocr.ex",
      "lib/req_llm/provider/declarations.ex",
      "lib/req_llm/provider/options.ex",
      "lib/req_llm/provider/reasoning.ex",
      "lib/req_llm/provider/response_builder.ex",
      "lib/req_llm/rerank.ex",
      "lib/req_llm/step/usage.ex",
      "lib/req_llm/stream_server.ex",
      "lib/req_llm/availability.ex",
      "lib/req_llm/doctor.ex",
      "lib/req_llm/model_operation.ex",
      "lib/req_llm/request_plan.ex",
      "lib/req_llm/video.ex"
    ]

    @allowlist [
      {"lib/req_llm/ocr.ex", ~s(model = ReqLLM.model!(%{provider: :google_vertex),
       "documentation example (C)"},
      {"lib/req_llm/ocr.ex", ~s(Model specification (e.g., `%{provider: :google_vertex),
       "documentation example (C)"},
      {"lib/req_llm/provider/options.ex",
       ~s(provider_options: [openai: [reasoning_summary: "auto"]]), "moduledoc example (C)"},
      {"lib/req_llm/provider/options.ex", "providers therefore use names such as `:azure`",
       "moduledoc text (C)"},
      {"lib/req_llm/provider/options.ex", "`:openrouter`, rather than an upstream wire protocol",
       "moduledoc text (C)"},
      {"lib/req_llm/provider/options.ex", "`:google`.", "moduledoc text (C)"},
      {"lib/req_llm/provider/options.ex",
       "iex> ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI",
       "doctest example (C)"},
      {"lib/req_llm/provider/response_builder.ex",
       "      ReqLLM.Providers.Anthropic.ResponseBuilder", "doc example result (C)"},
      {"lib/req_llm/provider/response_builder.ex",
       "    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder",
       "wire-protocol fallback for models of providers without a declaration (B)"},
      {"lib/req_llm/stream_server.ex", "provider_mod: ReqLLM.Providers.OpenAI,",
       "documentation example (C)"},
      {"lib/req_llm/stream_server.ex", ~s(model: %LLMDB.Model{provider: :openai, name: "gpt-4o"}),
       "documentation example (C)"}
    ]

    test "cleaned core files name no first-party provider outside the allowlist" do
      pattern = provider_identity_pattern()

      found =
        for file <- @cleaned_files,
            {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(pattern, line),
            not allowed?(file, line),
            do: "#{file}:#{number}: #{String.trim(line)}"

      assert found == []
    end

    test "the guard detects each form it forbids" do
      pattern = provider_identity_pattern()

      for line <- [
            "when provider in [:openai, :anthropic] do",
            "%LLMDB.Model{provider: :google} = model",
            "openai: \"OpenAI\",",
            "ReqLLM.Providers.Minimax.video_api_mod(model)"
          ] do
        assert Regex.match?(pattern, line), line
      end

      for line <- [
            "%StreamChunk{type: :meta, metadata: meta}",
            "meta: normalize_meta(fetch_value(body, :meta))"
          ] do
        refute Regex.match?(pattern, line), line
      end
    end
  end

  defp provider_identity_pattern do
    {:ok, modules} = :application.get_key(:req_llm, :modules)

    ids =
      for module <- modules,
          String.starts_with?(Atom.to_string(module), "Elixir.ReqLLM.Providers."),
          Code.ensure_loaded?(module),
          function_exported?(module, :provider_id, 0),
          id <- [module.provider_id()],
          is_atom(id),
          id != :meta,
          uniq: true,
          do: Regex.escape(Atom.to_string(id))

    alternation = ids |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")

    Regex.compile!(
      "(?<![\\w.:]):(#{alternation})(?![\\w?!])|(?<![\\w.:])(#{alternation}):\\s|ReqLLM\\.Providers\\.[A-Z]"
    )
  end

  defp allowed?(file, line) do
    Enum.any?(@allowlist, fn {allowed_file, fragment, _reason} ->
      allowed_file == file and String.contains?(line, fragment)
    end)
  end

  defp inline_models do
    specs =
      for provider <-
            [:openai, :anthropic, :openrouter, :groq, :xai, :google, :google_vertex] ++
              [:cohere, :uberllm, :azure, :meta, @third_party_id, @unknown_id],
          id <- [
            "gpt-4o",
            "gpt-image-1",
            "claude-sonnet-4",
            "gemini-2.5-pro",
            "rerank-v3.5",
            "embed-english-v3.0",
            "mistral-ocr-2505"
          ],
          do: %{provider: provider, id: id}

    extras = [
      %{provider: :google_vertex, id: "custom-ocr", family: "mistral-ocr"},
      %{provider: :google_vertex, id: "custom-ocr", extra: %{family: "mistral-ocr"}}
    ]

    capability_models =
      for {provider, capabilities} <- [
            {:google_vertex, %{ocr: %{enabled: true}}},
            {:google_vertex, %{ocr: true}},
            {@unknown_id, %{ocr: true}},
            {:openai, %{rerank: true}},
            {:cohere, %{rerank: %{enabled: true}}},
            {@third_party_id, %{rerank: %{enabled: true}}}
          ] do
        %{LLMDB.Model.new!(%{provider: provider, id: "custom"}) | capabilities: capabilities}
      end

    Enum.map(specs ++ extras, &LLMDB.Model.new!/1) ++ capability_models
  end

  defp advisory_modules(model) do
    case ReqLLM.provider(model.provider) do
      {:ok, module} -> [module, IdlessProvider]
      {:error, _} -> [IdlessProvider, ThirdPartyProvider]
    end
  end

  defp canonical_reasoning_opts do
    [
      [],
      [reasoning_token_budget: 1024],
      [reasoning_token_budget: 1024, reasoning_effort: :high],
      [reasoning_effort: :none],
      [reasoning_effort: "low"],
      [reasoning_effort: :max],
      [reasoning_effort: :minimal]
    ]
  end

  defp translated_reasoning_opts do
    [
      [],
      [thinking: %{budget_tokens: 1024}],
      [thinking: %{"budget_tokens" => 1024}],
      [thinking: %{budget_tokens: 9}],
      [google_thinking_level: :low],
      [google_thinking_level: :high],
      [google_thinking_level: "medium"],
      [google_thinking_level: :minimal]
    ]
  end

  defp pricing_requests do
    [
      Req.new(url: "https://api.openai.com/v1/responses", json: %{"service_tier" => "flex"})
      |> Req.Request.put_private(:req_llm_pricing_context, %{service_tier: "priority"}),
      Req.new(url: "https://api.anthropic.com/v1/messages", body: ~s({"speed":"fast"})),
      Req.new(
        url: "https://us.api.anthropic.com/v1/messages",
        json: %{"inference_geo" => "us", "speed" => "fast"}
      )
      |> Req.Request.put_private(:req_llm_pricing_context, inference_geo: "us")
    ]
  end

  defp pricing_bodies do
    [
      struct(ReqLLM.Response,
        provider_meta: %{service_tier: "flex", inference_geo: "us", speed: "fast"}
      ),
      %{"usage" => %{"service_tier" => "priority", "inference_geo" => "us"}},
      %{"service_tier" => "flex"},
      nil,
      "text"
    ]
  end

  defp stream_states(model) do
    for http_context <- [nil, %{url: "https://api.openai.com/v1/responses"}],
        pricing_context <- [nil, %{service_tier: "priority"}],
        canonical_json <- [nil, %{"speed" => "fast", "inference_geo" => "us"}] do
      %{
        model: model,
        http_context: http_context,
        pricing_context: pricing_context,
        canonical_json: canonical_json
      }
    end
  end

  defp stream_metadata do
    [
      %{},
      %{provider_meta: %{service_tier: "flex"}},
      %{
        provider_meta: %{"service_tier" => "priority", "inference_geo" => "us", "speed" => "fast"}
      }
    ]
  end

  defp old_stream_pricing(metadata, state) do
    provider = state.model.provider

    {OldPricing.stream_pricing_context(metadata, state), OldPricing.pricing_fact_keys(provider),
     OldPricing.merges_provider_metadata?(state)}
  end

  defp new_stream_pricing(metadata, state) do
    provider = state.model.provider

    {NewPricing.stream_pricing_context(metadata, state), NewPricing.pricing_fact_keys(provider),
     NewPricing.merges_provider_metadata?(state)}
  end

  defp canonical_json_values do
    [
      %{"generationConfig" => %{"responseMimeType" => "application/json"}},
      %{"generationConfig" => %{"responseMimeType" => "text/plain"}},
      %{"generationConfig" => %{}},
      %{},
      nil
    ]
  end

  defp old_effective_base_url(model) do
    OldBaseURL.base_url_from_application_config(model.provider) ||
      OldBaseURL.base_url_from_provider_metadata(model.provider) ||
      IdlessProvider.default_base_url()
  end

  defp anonymous_auth_opts do
    [
      [auth_mode: :none],
      [auth_mode: "none", headers: [{"Authorization", "Bearer x"}]],
      [auth_mode: :none, auth: {:bearer, "x"}],
      [auth_mode: :none, req_http_options: [headers: %{"authorization" => "x"}]],
      %{auth_mode: :none},
      [provider_options: [auth_mode: :none]]
    ]
  end
end
