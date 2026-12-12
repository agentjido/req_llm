defmodule ReqLLM.Kino.ModelPickerTest do
  use ExUnit.Case, async: false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Kino.ModelPicker
  alias ReqLLM.Kino.ModelPicker.Source

  @base_url "http://127.0.0.1:4444/v1"
  @http_options [http_options: [adapter: {HTTPTest, __MODULE__}]]
  @env_vars ~w(LB_LMSTUDIO_API_KEY LMSTUDIO_API_KEY LB_ANTHROPIC_API_KEY LB_OPENAI_API_KEY)

  setup do
    env = Map.take(System.get_env(), @env_vars)
    Enum.each(@env_vars, &System.delete_env/1)

    lmstudio_key = Application.fetch_env(:req_llm, :lmstudio_api_key)
    Application.delete_env(:req_llm, :lmstudio_api_key)

    on_exit(fn ->
      Enum.each(@env_vars, &System.delete_env/1)
      System.put_env(env)

      case lmstudio_key do
        {:ok, key} -> Application.put_env(:req_llm, :lmstudio_api_key, key)
        :error -> Application.delete_env(:req_llm, :lmstudio_api_key)
      end
    end)
  end

  test "discovers model IDs from LM Studio and keeps its endpoint in the selected model" do
    System.put_env("LB_LMSTUDIO_API_KEY", "fixture-lmstudio-key")
    System.put_env("LMSTUDIO_API_KEY", "fixture-env-key")
    base_url = Source.base_url!(:lmstudio, base_url: @base_url <> "/")

    HTTPTest.stub(__MODULE__, fn req ->
      uri = Request.build_uri(req)
      assert req.method == :get
      assert uri.path == "/v1/models"
      assert uri.port == 4444
      assert Request.get_header(req, "authorization") == "Bearer fixture-lmstudio-key"

      HTTPTest.json(%{
        "data" => [
          %{"id" => "org/chat:Q4"},
          %{"id" => "another-model"},
          %{"id" => "org/chat:Q4"},
          %{"id" => ""},
          %{"id" => 123},
          %{}
        ]
      })
    end)

    assert {:ok, [{"another-model", _}, {"org/chat:Q4", _}]} =
             Source.choices(:lmstudio, base_url, @http_options)

    assert {:ok,
            %LLMDB.Model{provider: :lmstudio, id: "org/chat:Q4", base_url: @base_url} = model} =
             Source.model(:lmstudio, "org/chat:Q4", base_url)

    refute inspect(model) =~ "fixture-lmstudio-key"
    assert ModelPicker.request_options(model) == [api_key: "fixture-lmstudio-key"]
  end

  test "handles LM Studio failures and keeps the manual ID available" do
    for {reply, message} <- [
          {fn -> HTTPTest.json(%{"data" => []}) end, "no models"},
          {fn -> HTTPTest.json(%{"unexpected" => true}) end, "invalid model list"},
          {fn -> HTTPTest.text(401, "fixture-secret-response") end, "LMSTUDIO_API_KEY"},
          {fn -> HTTPTest.transport_error(:econnrefused) end, "Could not get"}
        ] do
      HTTPTest.stub(__MODULE__, fn req ->
        assert Request.get_header(req, "authorization") == nil
        reply.()
      end)

      assert {:error, notice} = Source.choices(:lmstudio, @base_url, @http_options)
      assert notice =~ message
      refute notice =~ "fixture-secret-response"
    end

    assert {:ok, %LLMDB.Model{id: "manual/model:Q8", base_url: @base_url}} =
             Source.model(:lmstudio, "manual/model:Q8", @base_url)
  end

  test "requires a model and rejects an LM Studio URL with credentials" do
    assert {:error, "Select a model or enter a model ID."} = Source.model(:openai, nil, nil)

    assert_raise ArgumentError, ~r/ends in \/v1/, fn ->
      Source.base_url!(:lmstudio, base_url: "http://user:fixture-password@127.0.0.1:4444/v1")
    end
  end

  test "lists cloud text models from the catalog and accepts IDs outside the catalog" do
    HTTPTest.stub(__MODULE__, fn _req -> flunk("Cloud model selection must use the catalog") end)

    for provider <- [:anthropic, :openai] do
      assert {:ok, [{id, _label} | _] = choices} = Source.choices(provider, nil, @http_options)
      refute List.keymember?(choices, "text-embedding-3-small", 0)
      refute List.keymember?(choices, "gpt-realtime-2.1", 0)

      assert {:ok, %LLMDB.Model{provider: ^provider, id: ^id}} = Source.model(provider, id, nil)

      assert {:ok, %LLMDB.Model{provider: ^provider, id: "my-text-deployment"}} =
               Source.model(provider, "my-text-deployment", nil)
    end

    assert {:error, "Choose a model that supports text generation."} =
             Source.model(:openai, "text-embedding-3-small", nil)
  end

  test "uses the Livebook secret for the selected provider only" do
    assert {:ok, model} = Source.model(:anthropic, "my-deployment", nil)
    System.put_env("LB_OPENAI_API_KEY", "fixture-openai-key")
    System.put_env("LB_ANTHROPIC_API_KEY", "")
    assert ModelPicker.request_options(model) == []

    System.put_env("LB_ANTHROPIC_API_KEY", "fixture-anthropic-key")
    assert ModelPicker.request_options(model) == [api_key: "fixture-anthropic-key"]
    refute inspect(model) =~ "fixture-anthropic-key"
  end

  test "selects catalog and manual image models and rejects a text model" do
    assert {:ok, %LLMDB.Model{id: "gpt-image-2"}} =
             Source.model(:openai, "gpt-image-2", nil, :image)

    assert {:ok, %LLMDB.Model{id: "my-custom-image-model"}} =
             Source.model(:xai, "my-custom-image-model", nil, :image)

    assert {:error, "Choose a model that supports image generation."} =
             Source.model(:openai, "gpt-4o-mini", nil, :image)
  end
end
