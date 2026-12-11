defmodule ReqLLM.ModelInputRouterContractTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias ReqLLM.Router.Request

  @moduletag contract: :public_api

  defmodule SendingRouter do
    @behaviour ReqLLM.Router

    defstruct [:result, :test_pid]

    @impl true
    def resolve(%__MODULE__{result: result, test_pid: test_pid}, %Request{} = request) do
      send(test_pid, {:routed, request})
      result
    end
  end

  defmodule CallbackOnly do
    defstruct []

    def resolve(%__MODULE__{}, %Request{}), do: ReqLLM.model("openai:gpt-4o-mini")
  end

  setup do
    previous = Application.fetch_env(:req_llm, :warn_unverified_models)
    Application.put_env(:req_llm, :warn_unverified_models, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :warn_unverified_models, value)
        :error -> Application.delete_env(:req_llm, :warn_unverified_models)
      end
    end)

    :ok
  end

  describe "model/1 string forms" do
    test "equivalent string, at-format, and tuple forms return the same model" do
      assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"} = model} =
               ReqLLM.model("openai:gpt-4o-mini")

      for spec <- [
            "gpt-4o-mini@openai",
            {:openai, "gpt-4o-mini", []},
            {:openai, "gpt-4o-mini", temperature: 0.1},
            {:openai, id: "gpt-4o-mini"},
            {:openai, model: "gpt-4o-mini"}
          ] do
        assert ReqLLM.model(spec) == {:ok, model}
      end
    end

    test "whitespace after the provider separator is trimmed" do
      assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"}} =
               ReqLLM.model("openai: gpt-4o-mini")
    end

    test "malformed strings return bare atom reasons" do
      assert ReqLLM.model("bare-model") == {:error, :invalid_format}
      assert ReqLLM.model("") == {:error, :invalid_format}
      assert ReqLLM.model("openai:") == {:error, :empty_segment}
    end

    test "an unknown provider string returns a bare atom reason" do
      assert ReqLLM.model("invalid_provider:some-model") == {:error, :unknown_provider}
    end

    @tag suspected_defect: true
    test "model!/1 raises UndefinedFunctionError for bare atom reasons" do
      assert_raise UndefinedFunctionError, fn -> ReqLLM.model!("bare-model") end
      assert_raise UndefinedFunctionError, fn -> ReqLLM.model!("invalid_provider:some-model") end
    end
  end

  describe "model/1 tuple forms" do
    test "an unregistered provider in a tuple returns an invalid provider error" do
      for spec <- [{:nonexistent_prov, "some-model", []}, {:nonexistent_prov, id: "some-model"}] do
        assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :nonexistent_prov} = error} =
                 ReqLLM.model(spec)

        assert Exception.message(error) =~ "Provider :nonexistent_prov is not available"
      end
    end

    test "model!/1 raises the invalid provider error for tuples" do
      assert_raise ReqLLM.Error.Invalid.Provider, ~r/not available/, fn ->
        ReqLLM.model!({:nonexistent_prov, "some-model", []})
      end
    end

    @tag suspected_defect: true
    test "a keyword tuple without an id or model raises KeyError" do
      assert_raise KeyError, fn -> ReqLLM.model({:openai, temperature: 0.1}) end
    end

    @tag suspected_defect: true
    test "a three-element tuple with a non-binary model id raises KeyError" do
      assert_raise KeyError, fn -> ReqLLM.model({:openai, :not_binary, []}) end
    end

    @tag suspected_defect: true
    test "unsupported input values raise KeyError" do
      for input <- [42, nil, %URI{}, %CallbackOnly{}] do
        assert_raise KeyError, fn -> ReqLLM.model(input) end
      end
    end
  end

  describe "model/1 plain map specs" do
    test "a map with only :model fills :id and :provider_model_id" do
      assert {:ok, %LLMDB.Model{provider: :acme, id: "m", model: "m", provider_model_id: "m"}} =
               ReqLLM.model(%{provider: :acme, model: "m"})
    end

    test "string keys for the model fields are accepted" do
      assert {:ok, %LLMDB.Model{provider: :acme, id: "m", model: "m"}} =
               ReqLLM.model(%{"provider" => :acme, "model" => "m"})
    end

    test "an explicit :id wins over :model" do
      assert {:ok, %LLMDB.Model{id: "a", model: "a", provider_model_id: "a"}} =
               ReqLLM.model(%{provider: :acme, id: "a", model: "b"})
    end

    test "missing provider returns a validation error with the spec in context" do
      assert {:error,
              %ReqLLM.Error.Validation.Error{
                tag: :invalid_model_spec,
                context: [model: spec]
              }} = ReqLLM.model(%{provider: nil, id: "m"})

      assert spec =~ "id: \"m\""
    end

    test "missing id and model returns a validation error" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec} = error} =
               ReqLLM.model(%{provider: :acme})

      assert Exception.message(error) =~ "Inline model specs require :id or :model"
    end

    test "unknown provider strings return a validation error" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec} = error} =
               ReqLLM.model(%{provider: "not_registered_provider_xyz", id: "m"})

      assert Exception.message(error) =~ "existing provider atom or registered provider string"
    end

    test "schema violations return a validation error naming the field" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec} = error} =
               ReqLLM.model(%{provider: :acme, id: "m", limits: "bad"})

      assert Exception.message(error) =~ "Invalid inline model spec: limits"
    end

    test "model!/1 raises the validation error for invalid maps" do
      assert_raise ReqLLM.Error.Validation.Error, ~r/Invalid inline model spec/, fn ->
        ReqLLM.model!(%{provider: :acme, id: "m", limits: "bad"})
      end
    end
  end

  describe "model/1 full specs outside the catalog" do
    test "a full spec keeps its routing metadata without a warning" do
      spec = %{
        provider: :acme,
        id: "acme-chat-mini",
        base_url: "http://localhost:4000/v1",
        extra: %{custom: 1}
      }

      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{} = model} = ReqLLM.model(spec)
          assert model.provider == :acme
          assert model.id == "acme-chat-mini"
          assert model.model == "acme-chat-mini"
          assert model.provider_model_id == "acme-chat-mini"
          assert model.base_url == "http://localhost:4000/v1"
          assert model.extra == %{custom: 1}
        end)

      assert output == ""
    end

    test "model!/1 returns the same model as model/1" do
      spec = %{provider: :acme, id: "acme-chat-mini"}

      assert {:ok, model} = ReqLLM.model(spec)
      assert ReqLLM.model!(spec) == model
    end

    test "an explicit provider_model_id is kept" do
      assert {:ok, %LLMDB.Model{id: "alias", provider_model_id: "wire-id"}} =
               ReqLLM.model(%{provider: :acme, id: "alias", provider_model_id: "wire-id"})
    end
  end

  describe "model/1 LLMDB.Model values" do
    test "a struct keeps its explicit routing fields and fills the legacy model field" do
      struct_model =
        LLMDB.Model.new!(%{
          provider: :acme,
          id: "x",
          provider_model_id: "px",
          base_url: "http://x.test",
          extra: %{k: 1}
        })

      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{} = model} = ReqLLM.model(struct_model)
          assert model.provider == :acme
          assert model.id == "x"
          assert model.model == "x"
          assert model.provider_model_id == "px"
          assert model.base_url == "http://x.test"
          assert model.extra == %{k: 1}
        end)

      assert output == ""
    end
  end

  describe "model/1 unverified model warning" do
    test "a three-element tuple warns for an unknown model of a registered provider" do
      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{provider: :openai, id: "triple-unverified-model"}} =
                   ReqLLM.model({:openai, "triple-unverified-model", []})
        end)

      assert output =~ "Using unverified model: openai:triple-unverified-model"
      assert output =~ "ReqLLM.model(%{provider: :openai, id: \"triple-unverified-model\"})"
      assert output =~ "config :req_llm, warn_unverified_models: false"
    end

    test "a catalog model does not warn" do
      model =
        :openai
        |> LLMDB.models()
        |> Enum.find(&(LLMDB.Model.effective_status(&1) == "active" and &1.catalog_only != true))

      assert %LLMDB.Model{} = model

      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{}} = ReqLLM.model("openai:#{model.id}")
        end)

      assert output == ""
    end

    test "an unregistered provider fails without a warning" do
      output =
        capture_io(:stderr, fn ->
          assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
                   ReqLLM.model({:nonexistent_prov, "some-model", []})
        end)

      assert output == ""
    end
  end

  describe "model/1 per-provider fallbacks" do
    test "github_copilot builds an inline OpenAI chat model without a warning" do
      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{} = model} = ReqLLM.model("github_copilot:copilot-new-model")
          assert model.provider == :github_copilot
          assert model.id == "copilot-new-model"
          assert model.provider_model_id == "copilot-new-model"
          assert model.extra.wire == %{protocol: "openai_chat"}
        end)

      assert output == ""
    end

    test "typesafe models disable chat and streaming for every spec form" do
      for spec <- [
            "typesafe:ts-model",
            {:typesafe, id: "ts-model"},
            %{provider: :typesafe, id: "ts-model"},
            %{provider: "typesafe", id: "ts-model"}
          ] do
        assert {:ok, %LLMDB.Model{provider: :typesafe, id: "ts-model"} = model} =
                 ReqLLM.model(spec)

        assert model.capabilities.chat == false
        assert model.capabilities.streaming.text == false
        assert model.capabilities.streaming.tool_calls == false
      end
    end

    test "typesafe overrides explicit chat and streaming capabilities in a map" do
      assert {:ok, %LLMDB.Model{} = model} =
               ReqLLM.model(%{
                 provider: :typesafe,
                 id: "ts-model",
                 capabilities: %{chat: true, streaming: %{text: true, tool_calls: true}}
               })

      assert model.capabilities.chat == false
      assert model.capabilities.streaming.text == false
      assert model.capabilities.streaming.tool_calls == false
    end

    test "minimax falls back to inline metadata for a model outside the catalog" do
      output =
        capture_io(:stderr, fn ->
          assert {:ok, %LLMDB.Model{} = model} = ReqLLM.model("minimax:not-in-the-catalog")
          assert model.provider == :minimax
          assert model.id == "not-in-the-catalog"
          assert model.provider_model_id == "not-in-the-catalog"
          assert model.limits == %{context: 204_800, output: 2048}
          assert model.capabilities.chat == true
          assert model.capabilities.tools.enabled == true
          assert model.extra.wire == %{protocol: "openai_chat"}
        end)

      assert output == ""
    end

    test "openai_codex fallback marks unknown and inline models with the codex wire protocol" do
      for spec <- ["openai_codex:not-in-the-catalog", %{provider: :openai_codex, id: "inline"}] do
        assert {:ok, %LLMDB.Model{provider: :openai_codex} = model} = ReqLLM.model(spec)
        assert model.extra.wire.protocol == "openai_codex_responses"
        assert model.provider_model_id == model.id
      end
    end

    test "google tiered pricing is rewritten for inline specs of a tiered model" do
      assert {:ok, %LLMDB.Model{} = model} =
               ReqLLM.model(%{provider: :google, id: "gemini-2.5-pro"})

      assert model.cost == %{input: 1.25, output: 10.0, cache_read: 0.125}

      rates =
        model
        |> ReqLLM.Pricing.components()
        |> Map.new(fn component -> {component.id, component.rate} end)

      assert rates["token.input.standard_context"] == 1.25
      assert rates["token.input.long_context"] == 2.5
      assert rates["token.output.standard_context"] == 10.0
      assert rates["token.output.long_context"] == 15.0
      assert rates["token.cache_read.standard_context"] == 0.125
      assert rates["token.cache_read.long_context"] == 0.25
    end
  end

  describe "Router as a generation model input" do
    @tag suspected_defect: true
    test "model/1 does not accept a router" do
      router = %SendingRouter{result: {:error, :unused}, test_pid: self()}

      assert_raise KeyError, fn -> ReqLLM.model(router) end
      refute_received {:routed, _request}
    end

    @tag suspected_defect: true
    test "a struct without the router behaviour is not treated as a router" do
      assert_raise KeyError, fn -> ReqLLM.generate_text(%CallbackOnly{}, "Hello") end
    end

    test "Router.resolve/2 rejects values that are not structs" do
      assert {:ok, request} = Request.new("Hello")

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_router}} =
               ReqLLM.Router.resolve(%{not: :a_struct}, request)

      refute ReqLLM.Router.implementation?(%{})
      refute ReqLLM.Router.implementation?(:atom)
    end

    test "the router receives a normalized request with an empty default routing context" do
      router = %SendingRouter{result: {:error, :stop}, test_pid: self()}

      assert {:error, :stop} = ReqLLM.generate_text(router, "Hello")

      assert_receive {:routed, %Request{context: context, routing_context: routing_context}}
      assert routing_context == %{}
      assert %ReqLLM.Context{} = context
      assert Enum.map(context.messages, & &1.role) == [:user]
    end

    test "a system prompt option becomes a system message in the router context" do
      router = %SendingRouter{result: {:error, :stop}, test_pid: self()}

      assert {:error, :stop} = ReqLLM.generate_text(router, "Hello", system_prompt: "Be brief")

      assert_receive {:routed, %Request{context: context}}
      assert Enum.map(context.messages, & &1.role) == [:system, :user]
    end

    test "a context prompt reaches the router as its own messages" do
      router = %SendingRouter{result: {:error, :stop}, test_pid: self()}
      prompt = ReqLLM.Context.new([ReqLLM.Context.user("From a context")])

      assert {:error, :stop} = ReqLLM.generate_text(router, prompt)

      assert_receive {:routed, %Request{context: context}}
      assert Enum.map(context.messages, & &1.role) == [:user]
    end

    test "router errors pass through unchanged for any error term" do
      exception = %RuntimeError{message: "router failure"}

      for error <- [:atom_reason, {:tuple, 1}, exception] do
        router = %SendingRouter{result: {:error, error}, test_pid: self()}
        assert {:error, ^error} = ReqLLM.generate_text(router, "Hello")
        assert {:error, ^error} = ReqLLM.stream_text(router, "Hello")
      end
    end

    test "generate_text!/3 raises an exception returned by the router" do
      exception = %RuntimeError{message: "router failure"}
      router = %SendingRouter{result: {:error, exception}, test_pid: self()}

      assert_raise RuntimeError, "router failure", fn ->
        ReqLLM.generate_text!(router, "Hello")
      end
    end

    test "an invalid router result becomes a validation error through the facade" do
      for result <- [:nope, {:ok, "openai:gpt-4o-mini"}, {:ok, %{provider: :openai}}] do
        router = %SendingRouter{result: result, test_pid: self()}

        assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_router_result} = error} =
                 ReqLLM.generate_text(router, "Hello")

        assert Exception.message(error) =~ "must return {:ok, %LLMDB.Model{}}"
      end
    end

    test "a non-map routing context returns a validation error before routing" do
      router = %SendingRouter{result: {:error, :unused}, test_pid: self()}

      assert {:error,
              %ReqLLM.Error.Validation.Error{
                tag: :invalid_routing_context,
                context: [value: [:not, :a, :map]]
              }} = ReqLLM.generate_text(router, "Hello", routing_context: [:not, :a, :map])

      refute_received {:routed, _request}
    end

    test "an invalid prompt returns its error before routing" do
      router = %SendingRouter{result: {:error, :unused}, test_pid: self()}

      assert {:error, :invalid_prompt} = ReqLLM.generate_text(router, 42)
      refute_received {:routed, _request}
    end

    test "the routed model is used as returned and routing data stays out of the request" do
      routed_model =
        LLMDB.Model.new!(%{
          provider: :openai,
          id: "x-custom",
          provider_model_id: "wire-id",
          extra: %{wire: %{protocol: "openai_chat"}}
        })

      router = %SendingRouter{result: {:ok, routed_model}, test_pid: self()}
      test_pid = self()

      ReqLLM.HTTP.Test.stub(__MODULE__.RoutedHTTP, fn req ->
        uri = ReqLLM.HTTP.Request.build_uri(req)
        decoded_body = req.body |> IO.iodata_to_binary() |> Jason.decode!()
        send(test_pid, {:wire_request, uri.path, decoded_body})

        ReqLLM.HTTP.Test.json(%{
          "id" => "response-1",
          "model" => "wire-id",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello"}}],
          "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
        })
      end)

      assert {:ok, response} =
               ReqLLM.generate_text(router, "Hi",
                 api_key: "test-key",
                 system_prompt: "Be brief",
                 routing_context: %{tenant: "acme"},
                 http_options: [adapter: {ReqLLM.HTTP.Test, __MODULE__.RoutedHTTP}]
               )

      assert response.model == "wire-id"

      assert_receive {:wire_request, "/v1/chat/completions", body}
      assert body["model"] == "wire-id"
      assert Enum.map(body["messages"], & &1["role"]) == ["system", "user"]
      refute Map.has_key?(body, "routing_context")
    end
  end
end
