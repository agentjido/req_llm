defmodule ReqLLM.ModelRepeatCharacterizationTest do
  @moduledoc """
  Characterization of `ReqLLM.model/1` when it receives a model it already resolved.

  These tests record today's behavior, not desired behavior. Where a test asserts that
  a second resolution changes a model, the assertion documents a known gap; a change
  that removes the gap should update the assertion in the same commit.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 2]

  alias LLMDB.{Catalog, Model, Provider, Store}

  @moduletag contract: :public_api

  @catalog_specs [
    "openai:gpt-4o-mini",
    "anthropic:claude-sonnet-4-5-20250929",
    "google:gemini-2.5-pro",
    "openrouter:openai/gpt-4o"
  ]

  @doc false
  def changed_fields(%Model{} = left, %Model{} = right) do
    left = Map.from_struct(left)
    right = Map.from_struct(right)

    left
    |> Map.keys()
    |> Enum.filter(&(Map.fetch!(left, &1) != Map.fetch!(right, &1)))
    |> Enum.sort()
  end

  @doc false
  def resolve_three_times(input) do
    assert {:ok, first} = ReqLLM.model(input)
    assert {:ok, second} = ReqLLM.model(first)
    assert {:ok, third} = ReqLLM.model(second)
    {first, second, third}
  end

  describe "catalog models resolved from every spec form" do
    test "a second resolution fills provider_model_id and the third changes nothing" do
      for spec <- @catalog_specs do
        {first, second, third} = resolve_three_times(spec)

        assert first.provider_model_id == nil
        assert second.provider_model_id == first.id
        assert :provider_model_id in changed_fields(first, second)
        assert second == third
      end
    end

    test "gpt-4o-mini changes only provider_model_id on the second resolution" do
      {first, second, third} = resolve_three_times("openai:gpt-4o-mini")

      assert changed_fields(first, second) == [:provider_model_id]
      assert second.provider_model_id == "gpt-4o-mini"
      assert changed_fields(second, third) == []
    end

    test "Claude changes only provider_model_id on the second resolution" do
      {first, second, _third} = resolve_three_times("anthropic:claude-sonnet-4-5-20250929")

      assert changed_fields(first, second) == [:provider_model_id]
      assert second.provider_model_id == "claude-sonnet-4-5-20250929"
    end

    test "OpenRouter also gains family and the pricing merge strategy on the second resolution" do
      {first, second, third} = resolve_three_times("openrouter:openai/gpt-4o")

      assert changed_fields(first, second) == [:family, :pricing, :provider_model_id]
      assert first.family == nil
      assert second.family == "openai/gpt"
      assert second.provider_model_id == "openai/gpt-4o"
      refute Map.has_key?(first.pricing, :merge)
      assert second.pricing == Map.put(first.pricing, :merge, "merge_by_id")
      assert second == third
    end

    test "string, at-format, two-tuple, and three-tuple specs resolve to equal first models" do
      {:ok, from_string} = ReqLLM.model("openai:gpt-4o-mini")

      for spec <- [
            "gpt-4o-mini@openai",
            {:openai, "gpt-4o-mini", []},
            {:openai, "gpt-4o-mini", temperature: 0.7, not_a_model_option: true},
            {:openai, id: "gpt-4o-mini"},
            {:openai, model: "gpt-4o-mini"}
          ] do
        assert ReqLLM.model(spec) == {:ok, from_string}
      end
    end

    test "tuple options never reach the resolved model, so repeating the model drops them" do
      {:ok, model} = ReqLLM.model({:openai, "gpt-4o-mini", temperature: 0.7})

      refute Map.has_key?(Map.from_struct(model), :temperature)
      assert {:ok, second} = ReqLLM.model(model)
      assert changed_fields(model, second) == [:provider_model_id]
    end

    test "model!/1 returns the same first model as model/1 and keeps the same gap" do
      first = ReqLLM.model!("openai:gpt-4o-mini")

      assert {:ok, first} == ReqLLM.model("openai:gpt-4o-mini")
      assert ReqLLM.model!(first) != first
      assert ReqLLM.model!(ReqLLM.model!(first)) == ReqLLM.model!(first)
    end
  end

  describe "raw and enriched structs" do
    test "a raw struct is enriched on the first resolution and is already a fixed point" do
      raw = %Model{provider: :openai, id: "gpt-4o-mini"}

      {first, second, third} = resolve_three_times(raw)

      assert first.model == "gpt-4o-mini"
      assert first.provider_model_id == "gpt-4o-mini"
      assert first.family == "gpt-4o"
      assert first.extra == %{wire: %{protocol: "openai_responses"}}
      assert first == second
      assert second == third
      assert first != ReqLLM.model!("openai:gpt-4o-mini")
    end

    test "a raw struct and a catalog-resolved struct with the same identity stay different" do
      {:ok, from_raw} = ReqLLM.model(%Model{provider: :openai, id: "gpt-4o-mini"})
      {:ok, from_catalog} = ReqLLM.model("openai:gpt-4o-mini")
      {:ok, from_catalog_again} = ReqLLM.model(from_catalog)

      assert changed_fields(from_raw, from_catalog_again) != []
      assert from_raw.extra == %{wire: %{protocol: "openai_responses"}}
      assert Map.has_key?(from_catalog_again.extra, "api")
      assert from_raw.id == from_catalog_again.id
      assert from_raw.provider_model_id == from_catalog_again.provider_model_id
    end

    test "explicit non-nil fields survive enrichment and repeats" do
      raw = %Model{
        provider: :openai,
        id: "gpt-4o-mini",
        provider_model_id: "custom-route",
        model: "legacy-name"
      }

      {first, second, _third} = resolve_three_times(raw)

      assert first.provider_model_id == "custom-route"
      assert first.model == "gpt-4o-mini"
      assert second == first
    end

    test "a router-style raw struct and its resolved twin converge after one more resolution" do
      raw = %Model{provider: :anthropic, id: "claude-sonnet-4-5-20250929"}
      {:ok, enriched} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      {:ok, from_raw} = ReqLLM.model(raw)
      {:ok, from_enriched} = ReqLLM.model(enriched)

      assert changed_fields(from_raw, from_enriched) != []
      assert from_raw.provider_model_id == from_enriched.provider_model_id
      assert ReqLLM.model(from_raw) == {:ok, from_raw}
      assert ReqLLM.model(from_enriched) == {:ok, from_enriched}
    end

    test "an inline map and the struct it produced resolve to the same model" do
      attrs = %{
        provider: :acme,
        id: "acme-chat-mini",
        base_url: "http://localhost:4000/v1"
      }

      {first, second, third} = resolve_three_times(attrs)

      assert first.provider == :acme
      assert first.provider_model_id == "acme-chat-mini"
      assert first == second
      assert second == third
      assert ReqLLM.model(attrs) == {:ok, first}
    end

    test "string-keyed inline maps resolve like atom-keyed maps" do
      assert ReqLLM.model(%{"provider" => "openai", "id" => "gpt-4o-mini"}) ==
               ReqLLM.model(%{provider: :openai, id: "gpt-4o-mini"})
    end
  end

  describe "off-catalog and fallback models" do
    setup do
      previous = Application.fetch_env(:req_llm, :warn_unverified_models)
      Application.put_env(:req_llm, :warn_unverified_models, true)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:req_llm, :warn_unverified_models, value)
          :error -> Application.delete_env(:req_llm, :warn_unverified_models)
        end
      end)
    end

    test "off-catalog strings are fixed points and warn on every string resolution only" do
      for spec <- ["openai:not-in-the-catalog", "anthropic:not-in-the-catalog"] do
        {{:ok, first}, first_output} = with_io(:stderr, fn -> ReqLLM.model(spec) end)
        assert first_output =~ "Using unverified model"

        {second, second_output} = with_io(:stderr, fn -> ReqLLM.model(spec) end)
        assert second == {:ok, first}
        assert second_output =~ "Using unverified model"

        {repeat, repeat_output} = with_io(:stderr, fn -> ReqLLM.model(first) end)
        assert repeat == {:ok, first}
        assert repeat_output == ""
      end
    end

    test "provider fallbacks are fixed points without warnings" do
      for spec <- [
            "openai_codex:gpt-5-codex",
            "mistral:not-in-the-catalog",
            "minimax:not-in-the-catalog",
            "typesafe:not-in-the-catalog",
            "github_copilot:not-in-the-catalog"
          ] do
        {{first, second, third}, output} = with_io(:stderr, fn -> resolve_three_times(spec) end)

        assert first == second
        assert second == third
        assert output == ""
      end
    end

    test "the Codex fallback records its wire protocol on the first resolution" do
      {:ok, first} = ReqLLM.model("openai_codex:gpt-5-codex")

      assert first.provider == :openai_codex
      assert first.extra.wire.protocol == "openai_codex_responses"
      assert ReqLLM.model(first) == {:ok, first}
    end

    test "the typesafe fallback keeps chat disabled across repeats" do
      {first, second, _third} = resolve_three_times("typesafe:not-in-the-catalog")

      assert first.capabilities.chat == false
      assert second.capabilities == first.capabilities
    end

    test "disabling the unverified-model warning does not change the resolved model" do
      {{:ok, warned}, _output} =
        with_io(:stderr, fn -> ReqLLM.model("openai:not-in-the-catalog") end)

      Application.put_env(:req_llm, :warn_unverified_models, false)

      {quiet, output} = with_io(:stderr, fn -> ReqLLM.model("openai:not-in-the-catalog") end)

      assert quiet == {:ok, warned}
      assert output == ""
    end
  end

  describe "wire metadata" do
    test "OpenAI responses models get an atom-keyed protocol that repeats keep" do
      for id <- ["gpt-5", "gpt-5-codex"] do
        {first, second, third} = resolve_three_times(%Model{provider: :openai, id: id})

        assert first.extra == %{wire: %{protocol: "openai_responses"}}
        assert first == second
        assert second == third
      end
    end

    test "an explicit OpenAI chat protocol is never replaced" do
      raw = %Model{provider: :openai, id: "gpt-5", extra: %{wire: %{protocol: "openai_chat"}}}

      {first, second, _third} = resolve_three_times(raw)

      assert first.extra == %{wire: %{protocol: "openai_chat"}}
      assert second == first
    end

    test "string-keyed wire metadata gains an atom-keyed copy once and keeps both forms" do
      raw = %Model{
        provider: :openai,
        id: "gpt-5",
        extra: %{"wire" => %{"protocol" => "openai_chat"}}
      }

      {first, second, third} = resolve_three_times(raw)

      assert first.extra == %{
               :wire => %{:protocol => "openai_chat", "protocol" => "openai_chat"},
               "wire" => %{"protocol" => "openai_chat"}
             }

      assert second == first
      assert third == first
    end

    test "inline maps with string-keyed wire metadata normalize the same way" do
      assert {:ok, model} =
               ReqLLM.model(%{
                 provider: :openai,
                 id: "gpt-5",
                 extra: %{"wire" => %{"protocol" => "openai_chat"}}
               })

      assert model.extra.wire.protocol == "openai_chat"
      assert model.extra["wire"]["protocol"] == "openai_chat"
    end

    test "an empty string-keyed wire map receives the inferred protocol under the atom key only" do
      raw = %Model{provider: :openai, id: "gpt-5", extra: %{"wire" => %{}, other: 1}}

      {first, second, _third} = resolve_three_times(raw)

      assert first.extra == %{
               :other => 1,
               :wire => %{protocol: "openai_responses"},
               "wire" => %{}
             }

      assert second == first
    end

    test "string-keyed family is copied to the atom key unless the atom key exists" do
      {copied, copied_again, _} =
        resolve_three_times(%Model{provider: :openai, id: "x", extra: %{"family" => "fam"}})

      assert copied.extra == %{:family => "fam", "family" => "fam"}
      assert copied_again == copied

      {kept, kept_again, _} =
        resolve_three_times(%Model{
          provider: :openai,
          id: "x",
          extra: %{"family" => "string-family", family: "atom-family"}
        })

      assert kept.extra == %{:family => "atom-family", "family" => "string-family"}
      assert kept_again == kept
    end

    test "catalog models carry both wire key styles after one resolution" do
      {first, second, _third} = resolve_three_times("openai:gpt-4o-mini")

      assert first.extra.wire == %{
               :protocol => "openai_responses",
               "protocol" => "openai_responses"
             }

      assert first.extra["wire"] == %{"protocol" => "openai_responses"}
      assert second.extra == first.extra
    end

    test "a non-map wire value crashes instead of returning an error" do
      raw = %Model{provider: :openai, id: "gpt-5", extra: %{wire: "bad"}}

      assert_raise FunctionClauseError, fn -> ReqLLM.model(raw) end
    end

    test "Codex wire metadata is overwritten on every resolution" do
      raw = %Model{provider: :openai_codex, id: "x", extra: %{wire: %{protocol: "other"}}}

      {first, second, _third} = resolve_three_times(raw)

      assert first.extra == %{wire: %{protocol: "openai_codex_responses"}}
      assert second == first
    end
  end

  describe "Google tiered pricing" do
    @tiered_ids [
      "token.input.standard_context",
      "token.input.long_context",
      "token.output.standard_context",
      "token.output.long_context",
      "token.cache_read.standard_context",
      "token.cache_read.long_context"
    ]

    test "a raw Google struct gets tiered components and gains only the merge strategy later" do
      raw = %Model{provider: :google, id: "gemini-2.5-pro"}

      {first, second, third} = resolve_three_times(raw)

      assert Enum.map(first.pricing.components, & &1.id) == @tiered_ids
      assert first.cost == %{input: 1.25, output: 10.0, cache_read: 0.125}
      assert Map.keys(first.pricing) |> Enum.sort() == [:components, :currency]
      assert Map.keys(second.pricing) |> Enum.sort() == [:components, :currency, :merge]
      assert second.pricing.merge == "merge_by_id"
      assert changed_fields(first, second) == [:pricing]
      assert second.pricing.components == first.pricing.components
      assert second.cost == first.cost
      assert second == third
    end

    test "the catalog Google model repeats like OpenRouter and keeps its tiered components" do
      {first, second, third} = resolve_three_times("google:gemini-2.5-pro")

      assert changed_fields(first, second) == [:family, :pricing, :provider_model_id]
      assert first.family == nil
      assert second.family == "gemini-2.5"
      assert second.provider_model_id == "gemini-2.5-pro"
      assert {:ok, catalog_model} = LLMDB.model("google:gemini-2.5-pro")
      assert %{input: 1.25, output: 10.0, cache_read: 0.125} = first.cost
      assert first.cost == catalog_model.cost
      assert second.cost == first.cost
      refute Map.has_key?(first.pricing, :merge)
      assert second.pricing == Map.put(first.pricing, :merge, "merge_by_id")
      assert "tool.web_search" in Enum.map(first.pricing.components, & &1.id)
      assert second == third
    end

    test "tiered components carry the 200k input-token thresholds" do
      {:ok, model} = ReqLLM.model(%Model{provider: :google, id: "gemini-2.5-pro"})

      components = Map.new(model.pricing.components, &{&1.id, &1})

      assert components["token.input.standard_context"].applies_when == %{
               input_tokens: %{lte: 200_000}
             }

      assert components["token.input.long_context"].applies_when == %{
               input_tokens: %{gt: 200_000}
             }

      assert components["token.input.long_context"].rate == 2.5
      assert components["token.output.long_context"].rate == 15.0
      assert components["token.cache_read.long_context"].rate == 0.25
    end

    test "caller-supplied token pricing is replaced by the built-in tiers while other components stay" do
      raw = %Model{
        provider: :google,
        id: "gemini-2.5-pro",
        pricing: %{
          currency: "USD",
          components: [
            %{id: "token.input", rate: 9.0, per: 1_000_000, unit: "token", kind: "token"},
            %{id: "custom.thing", rate: 1.0}
          ]
        },
        cost: %{input: 9.0}
      }

      {first, second, third} = resolve_three_times(raw)

      assert Enum.map(first.pricing.components, & &1.id) == ["custom.thing" | @tiered_ids]
      assert first.cost.input == 1.25
      assert first.pricing.merge == "merge_by_id"
      assert second == first
      assert third == first
    end

    test "Google ids outside the built-in table keep their pricing untouched" do
      {first, second, _third} =
        resolve_three_times(%Model{provider: :google, id: "gemini-unknown"})

      assert first.pricing == nil
      assert second == first
    end

    test "a non-USD currency survives the tier rewrite" do
      {:ok, model} =
        ReqLLM.model(%Model{
          provider: :google,
          id: "gemini-2.5-pro",
          pricing: %{currency: "EUR"}
        })

      assert model.pricing.currency == "EUR"
      assert Enum.map(model.pricing.components, & &1.id) == @tiered_ids
    end
  end

  describe "catalog-only and disabled-operation flags" do
    test "catalog_only and execution survive every repeat unchanged" do
      for raw <- [
            %Model{provider: :openai, id: "gpt-4o-mini", catalog_only: true},
            %Model{
              provider: :openai,
              id: "gpt-4o-mini",
              execution: %{text: %{supported: false}}
            },
            %Model{
              provider: :openai,
              id: "gpt-4o-mini",
              execution: %{object: %{supported: false}}
            }
          ] do
        {first, second, third} = resolve_three_times(raw)

        assert first.catalog_only == raw.catalog_only
        assert first == second
        assert second == third
      end
    end

    test "disabled operations stay disabled and the other operation stays enabled" do
      {:ok, text_off} =
        ReqLLM.model(%Model{
          provider: :openai,
          id: "gpt-4o-mini",
          execution: %{text: %{supported: false}}
        })

      {:ok, object_off} =
        ReqLLM.model(%Model{
          provider: :openai,
          id: "gpt-4o-mini",
          execution: %{object: %{supported: false}}
        })

      assert text_off.execution.text.supported == false
      assert object_off.execution.object.supported == false
      assert ReqLLM.model(text_off) == {:ok, text_off}
      assert ReqLLM.model(object_off) == {:ok, object_off}
    end

    test "model/1 does not reject catalog-only or disabled-operation models" do
      assert {:ok, %Model{catalog_only: true}} =
               ReqLLM.model(%Model{provider: :openai, id: "gpt-4o-mini", catalog_only: true})

      assert {:ok, %Model{execution: %{text: %{supported: false}}}} =
               ReqLLM.model(%{
                 provider: :openai,
                 id: "gpt-4o-mini",
                 execution: %{text: %{supported: false}}
               })
    end
  end

  describe "invalid inputs" do
    test "unparseable and unknown-provider strings return bare atoms" do
      assert ReqLLM.model("") == {:error, :invalid_format}
      assert ReqLLM.model("no-colon") == {:error, :invalid_format}
      assert ReqLLM.model("not_a_provider:model") == {:error, :unknown_provider}
      assert ReqLLM.model("model@not_a_provider") == {:error, :unknown_provider}
      assert ReqLLM.model("azure-openai:model") == {:error, :unknown_provider}
    end

    test "unknown provider atoms in tuples keep their structured errors" do
      for spec <- [{:not_a_provider, "model", []}, {:not_a_provider, id: "model"}] do
        assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :not_a_provider}} =
                 ReqLLM.model(spec)
      end

      assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :"google-vertex"}} =
               ReqLLM.model({:"google-vertex", "gemini-2.5-pro", []})
    end

    test "structs without a provider return Zoi errors" do
      assert {:error, [%Zoi.Error{code: :required}]} =
               ReqLLM.model(%Model{id: "x", provider: nil})

      assert {:error, [%Zoi.Error{code: :invalid_type}]} =
               ReqLLM.model(%Model{provider: "openai", id: "x"})
    end

    test "inline maps without an id or model return a validation error" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec} = error} =
               ReqLLM.model(%{provider: :openai})

      assert Exception.message(error) =~ "Inline model specs require :id or :model"
    end

    test "a struct without a string id fails before catalog enrichment" do
      for id <- [nil, 42] do
        assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec}} =
                 ReqLLM.model(%Model{provider: :openai, id: id})
      end
    end

    test "values that match no spec form return validation errors" do
      for invalid <- [42, nil, :openai, [], {:openai, 1, []}] do
        assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec}} =
                 ReqLLM.model(invalid)
      end
    end

    test "two-tuples without a binary id return a parameter error" do
      for invalid <- [{:openai, []}, {:openai, id: 1}, {:openai, temperature: 0.5}] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
                 ReqLLM.model(invalid)

        assert parameter =~ ":id or :model"
      end
    end

    test "a three-tuple with a non-keyword option container still resolves" do
      assert ReqLLM.model({:openai, "gpt-4o-mini", :not_a_keyword}) ==
               ReqLLM.model("openai:gpt-4o-mini")
    end

    test "model!/1 raises the returned validation or parameter error" do
      assert_raise ReqLLM.Error.Validation.Error, fn ->
        ReqLLM.model!(%{provider: :openai})
      end

      assert_raise ReqLLM.Error.Invalid.Parameter, fn -> ReqLLM.model!({:openai, []}) end
    end
  end
end

defmodule ReqLLM.ModelRepeatCharacterizationTest.PrefixedRoutesTest do
  @moduledoc """
  Repeat resolution of prefixed routes against a small installed catalog. The
  catalog is installed once for the module, since replacing the loaded catalog is
  the most expensive step.
  """

  use ExUnit.Case, async: false

  import ReqLLM.ModelRepeatCharacterizationTest,
    only: [changed_fields: 2, resolve_three_times: 1]

  alias LLMDB.{Catalog, Model, Provider, Store}

  @moduletag contract: :public_api

  @sonnet "anthropic.claude-sonnet-4-5-20250929-v1:0"

  setup_all do
    snapshot = Store.snapshot()
    opts = Store.last_opts()

    providers = [
      Provider.new!(%{id: :amazon_bedrock}),
      Provider.new!(%{id: :anthropic, extra: %{model_id_prefixes: ["zone."]}})
    ]

    models = [
      Model.new!(%{provider: :amazon_bedrock, id: @sonnet, capabilities: %{chat: true}}),
      Model.new!(%{
        provider: :anthropic,
        id: "claude-versioned",
        provider_model_id: "claude-api-version"
      })
    ]

    catalog =
      Catalog.build(providers, models, models,
        filters: %{allow: :all, deny: %{}},
        loaded_at: nil,
        digest: "model-repeat-characterization"
      )

    Store.put!(catalog, [])

    on_exit(fn ->
      if snapshot, do: Store.put!(snapshot, opts), else: Store.clear!()
    end)
  end

  describe "prefixed routes" do
    test "a prefixed Bedrock profile keeps its route and gains only family on the second resolution" do
      {first, second, third} = resolve_three_times("amazon_bedrock:eu." <> @sonnet)

      assert first.id == @sonnet
      assert first.provider_model_id == "eu." <> @sonnet
      assert second.provider_model_id == first.provider_model_id
      assert second.id == first.id
      assert changed_fields(first, second) == [:family]
      assert first.family == nil
      assert second.family == "anthropic.claude-sonnet-4-5-20250929"
      assert second == third
    end

    test "a provider-defined prefix keeps its exact API route across repeats" do
      {first, second, third} = resolve_three_times("anthropic:zone.claude-versioned")

      assert first.id == "claude-versioned"
      assert first.provider_model_id == "zone.claude-api-version"
      assert second.provider_model_id == first.provider_model_id
      assert changed_fields(first, second) == [:family]
      assert second == third
    end

    test "a catalog model with an explicit API ID keeps it across repeats" do
      {first, second, third} = resolve_three_times("anthropic:claude-versioned")

      assert first.provider_model_id == "claude-api-version"
      assert second.provider_model_id == "claude-api-version"
      assert changed_fields(first, second) == [:family]
      assert second == third
    end

    test "resolving the bare canonical ID of a resolved prefixed model drops the prefix" do
      {:ok, prefixed} = ReqLLM.model("amazon_bedrock:eu." <> @sonnet)
      {:ok, bare} = ReqLLM.model("amazon_bedrock:" <> prefixed.id)

      assert prefixed.provider_model_id == "eu." <> @sonnet
      assert bare.provider_model_id == nil
      assert ReqLLM.model(bare) |> elem(1) |> Map.fetch!(:provider_model_id) == @sonnet
    end
  end
end
