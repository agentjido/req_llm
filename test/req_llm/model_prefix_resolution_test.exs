defmodule ReqLLM.ModelPrefixResolutionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias LLMDB.Model
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Test.CatalogFixture

  @moduletag contract: :public_api

  @sonnet "anthropic.claude-prefix-fixture-v1:0"
  @opus "anthropic.claude-regional-fixture"

  setup_all do
    warn_unverified_models = Application.fetch_env(:req_llm, :warn_unverified_models)
    Application.put_env(:req_llm, :warn_unverified_models, true)

    on_exit(fn ->
      case warn_unverified_models do
        {:ok, value} -> Application.put_env(:req_llm, :warn_unverified_models, value)
        :error -> Application.delete_env(:req_llm, :warn_unverified_models)
      end
    end)

    models = [
      catalog_model(@sonnet, 3.0, aliases: ["sonnet"], provider_model_id: "global." <> @sonnet),
      catalog_model("cohere.embed-prefix-fixture", 0.1,
        provider_model_id: "cohere.embed-prefix-fixture:0"
      ),
      catalog_model(@opus, 5.0),
      catalog_model("eu." <> @opus, 5.5),
      catalog_model("claude-versioned-fixture", 3.0,
        aliases: ["claude-short-fixture"],
        provider_model_id: "claude-api-version-fixture"
      ),
      catalog_model("jp.claude-versioned-fixture", 3.0,
        provider_model_id: "jp.claude-api-version-fixture"
      ),
      %{provider: :openai, id: "gpt-test-fixture", aliases: ["gpt-short-fixture"]}
    ]

    CatalogFixture.install!(:req_llm_prefix_fixtures, models)
  end

  test "all spec forms replace a default profile with the resolved profile" do
    for spec <- specs(:amazon_bedrock, "eu." <> @sonnet) do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == @sonnet
      assert model.provider_model_id == "eu." <> @sonnet
    end
  end

  test "prefixed aliases use the canonical API ID" do
    for spec <- specs(:amazon_bedrock, "us.sonnet") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == @sonnet
      assert model.provider_model_id == "us." <> @sonnet
    end
  end

  test "an existing API prefix is not duplicated" do
    for spec <- specs(:amazon_bedrock, "global." <> @sonnet) do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.provider_model_id == "global." <> @sonnet
    end
  end

  test "the API ID suffix is retained when the canonical ID has no suffix" do
    for spec <- specs(:amazon_bedrock, "global.cohere.embed-prefix-fixture") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == "cohere.embed-prefix-fixture"
      assert model.provider_model_id == "global.cohere.embed-prefix-fixture:0"
    end
  end

  test "all spec forms use the regional model and its prices" do
    model_id = "eu." <> @opus
    usage = %{input_tokens: 1_000_000, output_tokens: 1_000_000}

    for spec <- specs(:amazon_bedrock, model_id) do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == model_id
      assert model.cost.input == 5.5
      assert model.cost.output == 27.5
      assert model.provider_model_id == model_id
      assert {:ok, cost} = ReqLLM.Billing.calculate(usage, model)
      assert cost.input_cost == 5.5
      assert cost.output_cost == 27.5
      assert cost.total == 33.0
    end
  end

  test "requests use the same resolved profile for all spec forms and transports" do
    context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

    opts = [
      access_key_id: "AKIATEST",
      secret_access_key: "secretTEST",
      region: "us-east-1",
      use_converse: false,
      max_tokens: 32
    ]

    for spec <- specs(:amazon_bedrock, "eu.sonnet") do
      model = ReqLLM.model!(spec)
      assert {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Request.build_uri(request).path == "/model/eu.#{@sonnet}/invoke"

      stream_opts = Keyword.put(opts, :stream, true)

      assert {:ok, stream_request} =
               AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

      assert Request.build_uri(stream_request).path ==
               "/model/eu.#{@sonnet}/invoke-with-response-stream"
    end
  end

  test "unprefixed aliases retain their catalog API ID" do
    for spec <- specs(:amazon_bedrock, "sonnet") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.provider_model_id == "global." <> @sonnet
    end

    for spec <- specs(:amazon_bedrock, "claude-short-fixture") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == "claude-versioned-fixture"
      assert model.provider_model_id == "claude-api-version-fixture"
    end
  end

  test "an exact regional offer retains its API route" do
    for spec <- specs(:amazon_bedrock, "jp.claude-versioned-fixture") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == "jp.claude-versioned-fixture"
      assert model.provider_model_id == "jp.claude-api-version-fixture"
    end
  end

  test "a base alias retains the US GovCloud prefix" do
    for spec <- specs(:amazon_bedrock, "us-gov.claude-short-fixture") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.id == "claude-versioned-fixture"
      assert model.provider_model_id == "us-gov.claude-api-version-fixture"
    end
  end

  test "inline maps and structs keep their explicit route" do
    attrs = %{provider: :amazon_bedrock, id: @sonnet, provider_model_id: "custom-deployment"}

    for spec <- [attrs, Model.new!(attrs)] do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.provider_model_id == "custom-deployment"
    end
  end

  test "at-format specs support providers registered only in ReqLLM" do
    for spec <- specs(:openai_codex, "gpt-short-fixture") do
      assert {:ok, model} = ReqLLM.model(spec)
      assert model.provider == :openai_codex
      assert model.id == "gpt-test-fixture"
      assert model.provider_model_id == "gpt-test-fixture"
    end
  end

  test "unknown at-format models retain the registered provider's fallback" do
    output =
      capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("new-model:0@openai_codex")
        assert model.provider == :openai_codex
        assert model.id == "new-model:0"
        assert model.provider_model_id == "new-model:0"
      end)

    assert output == ""
  end

  test "a registered at-format provider takes precedence over a colon in the model ID" do
    for model_id <- ["openai:new-model", "openai:new-model:0"] do
      assert {:ok, model} = ReqLLM.model("#{model_id}@openai_codex")
      assert model.provider == :openai_codex
      assert model.id == model_id
      assert model.provider_model_id == model_id
    end
  end

  test "unknown catalog models use the same fallback for every spec form" do
    for spec <- specs(:amazon_bedrock, "eu.new-model:0") do
      output =
        capture_io(:stderr, fn ->
          assert {:ok, model} = ReqLLM.model(spec)
          assert model.provider == :amazon_bedrock
          assert model.id == "eu.new-model:0"
          assert model.provider_model_id == "eu.new-model:0"
        end)

      assert output =~ "Using unverified model: amazon_bedrock:eu.new-model:0"
    end
  end

  test "malformed strings do not enter the unverified-model fallback" do
    output =
      capture_io(:stderr, fn ->
        for spec <- ["openai:", "@openai_codex", "openai_codex:", "bare-model"] do
          assert {:error, _reason} = ReqLLM.model(spec)
        end
      end)

    assert output == ""
  end

  defp specs(provider, model_id) do
    provider_name = Atom.to_string(provider)

    [
      "#{provider_name}:#{model_id}",
      "#{model_id}@#{provider_name}",
      "#{String.replace(provider_name, "_", "-")}:#{model_id}",
      {provider, model_id, []},
      {provider, id: model_id},
      {provider, model: model_id}
    ]
  end

  defp catalog_model(id, rate, attrs \\ []) do
    %{provider: :amazon_bedrock, id: id, capabilities: %{chat: true}}
    |> Map.merge(Map.new(attrs))
    |> Map.put(:cost, %{input: rate, output: rate * 5})
    |> Map.put(:pricing, %{
      currency: "USD",
      components: [
        %{id: "token.input", kind: "token", per: 1_000_000, rate: rate},
        %{id: "token.output", kind: "token", per: 1_000_000, rate: rate * 5}
      ]
    })
    |> Model.new!()
  end
end
