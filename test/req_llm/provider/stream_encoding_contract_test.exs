defmodule ReqLLM.Provider.StreamEncodingContractTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias ReqLLM.{Context, Message, Tool}
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Streaming.FinchClient
  alias ReqLLM.Test.Helpers

  defmodule EncoderFailure do
    use ReqLLM.Provider,
      id: :issue1068_encoder,
      default_base_url: "https://example.invalid/v1",
      default_env_key: "ISSUE1068_UNUSED_KEY"

    @impl ReqLLM.Provider
    def build_body(_operation, _model, _input, _opts) do
      raise(ArgumentError, "ISSUE1068_ENCODER_FAILURE")
    end
  end

  defp tool(name, callback) do
    Tool.new!(name: name, description: "Review probe", parameter_schema: [], callback: callback)
  end

  defp stream_result(result) do
    {:ok, result.()}
  rescue
    error -> {:raised, error.__struct__}
  catch
    :exit, reason -> {:exit, reason}
  end

  defp normalize_prepare_result({:ok, %Request{} = request}) do
    {:ok, request.method, Request.build_url(request), request.headers,
     Helpers.decoded_request_body(request)}
  end

  defp normalize_prepare_result({:error, error}) when is_exception(error) do
    {:error, error.__struct__, Exception.message(error)}
  end

  defp normalize_prepare_result(other), do: other

  defp buffered_body(provider, model, context, opts) do
    {:ok, request} = provider.prepare_request(:chat, model, context, opts)
    Helpers.decoded_request_body(request)
  end

  test "encoder rejection returns an error without reducing request content" do
    model = %LLMDB.Model{provider: :issue1068_encoder, id: "probe"}

    context =
      Context.new([
        %Message{
          role: :user,
          content: [
            ContentPart.text("probe"),
            ContentPart.video_url("https://example.invalid/video.mp4")
          ]
        }
      ])

    assert {:error, {:build_request_failed, error}} =
             FinchClient.build_stream_request(
               EncoderFailure,
               model,
               context,
               [api_key: "probe", tools: [tool("probe_tool", fn _ -> {:ok, :ok} end)]],
               ReqLLM.Finch
             )

    assert Exception.message(error) =~ "ISSUE1068_ENCODER_FAILURE"
    model = %{model | provider: :cerebras}

    assert {:error, {:build_request_failed, error}} =
             FinchClient.build_stream_request(
               ReqLLM.Providers.Cerebras,
               model,
               context,
               [api_key: "probe"],
               ReqLLM.Finch
             )

    assert Exception.message(error) =~ "Video URLs are not supported"
  end

  test "Cerebras strict model metadata is preserved in streaming encoding" do
    model = %LLMDB.Model{
      provider: :cerebras,
      id: "probe",
      capabilities: %{tools: %{strict: true}}
    }

    context = Context.new([Context.user("probe")])
    opts = [api_key: "probe", tools: [tool("probe_tool", fn _ -> {:ok, :ok} end)]]
    buffered = buffered_body(ReqLLM.Providers.Cerebras, model, context, opts)
    assert buffered["tools"] |> hd() |> get_in(["function", "strict"]) == true

    assert {:ok, finch_request, _http_context, _canonical_json} =
             FinchClient.build_stream_request(
               ReqLLM.Providers.Cerebras,
               model,
               context,
               opts,
               ReqLLM.Finch
             )

    streaming = Jason.decode!(finch_request.body)
    assert streaming["tools"] == buffered["tools"]
  end

  test "provider streaming uses the generated default processing path" do
    providers = [
      ReqLLM.Providers.Groq,
      ReqLLM.Providers.Mistral,
      ReqLLM.Providers.Minimax,
      ReqLLM.Providers.ZaiCodingPlan
    ]

    cases = [
      [api_key: "probe"],
      [
        api_key: "probe",
        base_url: "https://example.invalid/custom",
        temperature: 0.2,
        http_options: [headers: [{"x-probe", "1"}]]
      ],
      [api_key: "probe", temperature: :invalid]
    ]

    for provider <- providers, opts <- cases do
      model = %LLMDB.Model{provider: provider.provider_id(), id: "probe"}
      context = Context.new([Context.user("probe")])
      stream_opts = Keyword.put(opts, :stream, true)

      current =
        stream_result(fn ->
          provider.prepare_request(:chat, model, context, stream_opts)
          |> normalize_prepare_result()
        end)

      default =
        stream_result(fn ->
          Defaults.prepare_request(provider, :chat, model, context, stream_opts)
          |> normalize_prepare_result()
        end)

      assert current == default
    end
  end

  test "strict and non-strict models have identical buffered and streaming schemas" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "minLength" => 2},
        "count" => %{"type" => "integer", "minimum" => 1}
      }
    }

    tool =
      Tool.new!(
        name: "schema_tool",
        description: "Schema",
        parameter_schema: schema,
        callback: fn _ -> {:ok, :ok} end
      )

    context = Context.new([Context.user("probe")])

    for strict <- [true, false] do
      model = %LLMDB.Model{
        provider: :cerebras,
        id: "probe",
        capabilities: %{tools: %{strict: strict}}
      }

      opts = [api_key: "probe", tools: [tool]]
      buffered = buffered_body(ReqLLM.Providers.Cerebras, model, context, opts)

      assert {:ok, finch_request, _http_context, _canonical_json} =
               FinchClient.build_stream_request(
                 ReqLLM.Providers.Cerebras,
                 model,
                 context,
                 opts,
                 ReqLLM.Finch
               )

      assert Jason.decode!(finch_request.body)["tools"] == buffered["tools"]
      function = hd(buffered["tools"])["function"]

      if strict do
        assert function["strict"]
        assert function["parameters"]["properties"]["count"]["minimum"] == 1
      else
        refute function["strict"]
        refute function["parameters"]["properties"]["count"]["minimum"]
      end
    end
  end

  defmodule ModelEncoder do
    use ReqLLM.Provider,
      id: :model_encoder,
      default_base_url: "https://example.invalid",
      default_env_key: "UNUSED_TEST_KEY"

    @impl ReqLLM.Provider
    def build_body(_operation, model, _input, opts) do
      %{model_metadata: model.id, stream: Keyword.get(opts, :stream, false)}
    end
  end

  test "custom encoders receive the supplied model" do
    model = %LLMDB.Model{provider: :model_encoder, id: "explicit-model"}

    assert {:ok, finch_request, _http_context, _canonical_json} =
             FinchClient.build_stream_request(
               ModelEncoder,
               model,
               Context.new([]),
               [api_key: "probe"],
               ReqLLM.Finch
             )

    assert Jason.decode!(finch_request.body) == %{
             "model_metadata" => "explicit-model",
             "stream" => true
           }
  end

  test "valid streaming requests retain images, tools, tool results, and provider options" do
    tool = tool("probe_tool", fn _ -> {:ok, :ok} end)

    context =
      Context.new([
        %Message{
          role: :user,
          content: [
            ContentPart.text("probe"),
            ContentPart.image_url("https://example.invalid/image.png")
          ]
        },
        Context.assistant("", tool_calls: [{"probe_tool", %{}, id: "call_1"}]),
        Context.tool_result_message("probe_tool", "call_1", "result")
      ])

    model = %LLMDB.Model{provider: :mistral, id: "probe"}
    opts = [api_key: "probe", tools: [tool], provider_options: [random_seed: 123]]

    assert {:ok, finch_request, _http_context, _canonical_json} =
             FinchClient.build_stream_request(
               ReqLLM.Providers.Mistral,
               model,
               context,
               opts,
               ReqLLM.Finch
             )

    body = Jason.decode!(finch_request.body)
    assert body["random_seed"] == 123
    assert length(body["tools"]) == 1
    assert Enum.any?(hd(body["messages"])["content"], &(&1["type"] == "image_url"))
    assert List.last(body["messages"])["tool_call_id"] == "call_1"
  end
end
