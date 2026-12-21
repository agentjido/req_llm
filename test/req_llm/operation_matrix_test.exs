defmodule ReqLLM.OperationMatrixTest do
  @moduledoc """
  Pins how each operation source answers today, operation by operation:
  model categories (`ReqLLM.ModelOperation`), execution atoms
  (`ReqLLM.RequestPlan`), tuple default schemas (`ReqLLM.ModelInput`),
  provider option schemas (`ReqLLM.Provider.Options`) and dispatch
  (`ReqLLM.Provider.Adapter`), with plan modes, capability predicates and
  compatibility scenario IDs.

  The expected tables below are written by hand. They intentionally record
  disagreements between sources, such as categories that are not execution
  atoms and execution atoms without a tuple schema.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Compatibility.ScenarioCatalog
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.ModelOperation
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan

  defmodule ProbeProvider do
    use ReqLLM.Provider,
      id: :operation_matrix_probe,
      default_base_url: "https://operation-matrix.example/v1"
  end

  @execution_operations [
    :chat,
    :object,
    :embedding,
    :image,
    :speech,
    :transcription,
    :rerank,
    :ocr,
    :video,
    :video_query,
    :video_upload,
    :video_retrieve,
    :compact,
    :evaluate
  ]

  @categories [
    :text,
    :embedding,
    :image,
    :speech,
    :transcription,
    :rerank,
    :ocr,
    :video,
    :evaluate,
    :all
  ]

  @custom_atoms [:embed, :stream_custom, :image_stream, :unknown]

  @all_atoms Enum.uniq(@execution_operations ++ @categories ++ @custom_atoms)

  @tuple_schemas %{
    chat: ReqLLM.Generation,
    object: ReqLLM.Generation,
    embedding: ReqLLM.Embedding,
    image: ReqLLM.Images,
    speech: ReqLLM.Speech,
    transcription: ReqLLM.Transcription,
    rerank: ReqLLM.Rerank,
    ocr: ReqLLM.OCR,
    video: ReqLLM.Video,
    compact: ReqLLM.Compaction,
    evaluate: ReqLLM.Evaluation
  }

  @ambiguous_tuple_keys %{
    chat: [:stream, :stream_transport, :defer_http_events_until_telemetry?, :on_finch_request],
    object: [:stream, :stream_transport, :defer_http_events_until_telemetry?, :on_finch_request],
    rerank: [:query, :documents]
  }

  @provider_schemas %{
    embedding: {ReqLLM.Embedding, [:return_usage]},
    image: {ReqLLM.Images, []},
    rerank: {ReqLLM.Rerank, []},
    video: {ReqLLM.Video, []}
  }

  @gateway_operations [:chat, :object, :rerank, :transcription, :evaluate]

  @schema_modules [
    ReqLLM.Generation,
    ReqLLM.Embedding,
    ReqLLM.Images,
    ReqLLM.Speech,
    ReqLLM.Transcription,
    ReqLLM.Rerank,
    ReqLLM.OCR,
    ReqLLM.Video,
    ReqLLM.Compaction,
    ReqLLM.Evaluation
  ]

  setup_all do
    {:ok, id} = ReqLLM.Providers.register(ProbeProvider)
    on_exit(fn -> ReqLLM.Providers.unregister(id) end)
    :ok
  end

  describe "model categories" do
    test "categories are a separate vocabulary from execution atoms" do
      assert ModelOperation.operations() == @categories
      assert ModelOperation.names() == Enum.sort(Enum.map(@categories, &Atom.to_string/1))

      for atom <- @all_atoms do
        assert ModelOperation.known?(atom) == atom in @categories, inspect(atom)

        expected = if atom in @categories, do: atom, else: :unknown
        assert ModelOperation.normalize(atom) == expected, inspect(atom)
        assert ModelOperation.normalize(" #{String.upcase(Atom.to_string(atom))} ") == expected
      end

      assert ModelOperation.normalize(nil) == :text
    end

    test "each execution atom maps to one model category" do
      assert Map.new(@execution_operations, &{&1, ReqLLM.OperationDefinition.category(&1)}) ==
               %{
                 chat: :text,
                 object: :text,
                 compact: :text,
                 embedding: :embedding,
                 image: :image,
                 speech: :speech,
                 transcription: :transcription,
                 rerank: :rerank,
                 ocr: :ocr,
                 video: :video,
                 video_query: :video,
                 video_upload: :video,
                 video_retrieve: :video,
                 evaluate: :evaluate
               }

      assert ReqLLM.OperationDefinition.operations() == @execution_operations
      assert ReqLLM.OperationDefinition.categories() == @categories
    end

    test "category names and sample config keys" do
      expected = %{
        text: {"core", :sample_text_models},
        embedding: {"embedding", :sample_embedding_models},
        image: {"image", :sample_image_models},
        speech: {"speech", :sample_speech_models},
        transcription: {"transcription", :sample_transcription_models},
        rerank: {"rerank", :sample_rerank_models},
        ocr: {"ocr", :sample_ocr_models},
        video: {"video", :sample_video_models},
        evaluate: {"evaluate", :sample_evaluate_models},
        all: {"core", :sample_text_models},
        chat: {"core", :sample_chat_models},
        video_query: {"core", :sample_video_query_models},
        unknown: {"core", :sample_unknown_models}
      }

      for {operation, {category, config_key}} <- expected do
        assert {ModelOperation.category(operation), ModelOperation.config_key(operation)} ==
                 {category, config_key},
               inspect(operation)
      end
    end
  end

  describe "capability predicates" do
    @capability_rows [
      {"gpt-4o", [provider: :openai, capabilities: %{chat: true}, out: [:text]], "text",
       [:text, :all]},
      {"gpt-image-1.5", [provider: :openai, out: [:image]], "image", [:image, :all]},
      {"claude-image-x", [provider: :anthropic, out: [:text]], "image", [:all]},
      {"text-embedding-3-small", [provider: :openai, capabilities: %{embeddings: true}],
       "embedding", [:embedding, :all]},
      {"eleven_multilingual_v2", [provider: :elevenlabs, in: [:text], out: [:audio]], "speech",
       [:speech, :all]},
      {"whisper-large-v3", [provider: :groq, in: [:audio], out: [:text]], "transcription",
       [:transcription, :all]},
      {"stepaudio-2.5-asr-stream", [provider: :stepfun, in: [:audio], out: [:text]],
       "transcription", [:all]},
      {"rerank-v3.5", [provider: :cohere], "rerank", [:rerank, :all]},
      {"mistral-ocr-2505", [provider: :google_vertex], "ocr", [:ocr, :all]},
      {"mistral-ocr-latest", [provider: :mistral], "ocr", [:all]},
      {"MiniMax-Hailuo-02", [provider: :minimax], "video", [:video, :all]},
      {"judge", [provider: :openrouter, capabilities: %{chat: false, evaluate: true}], "evaluate",
       [:evaluate, :all]},
      {"judge-chat",
       [provider: :openrouter, capabilities: %{chat: true, evaluate: true}, out: [:text]], "text",
       [:text, :evaluate, :all]}
    ]

    for {id, attrs, type, supported} <- @capability_rows do
      test "#{id} on #{attrs[:provider]}: supported categories and type" do
        model = capability_model(unquote(id), unquote(Macro.escape(attrs)))

        assert Enum.filter(@all_atoms, &ModelOperation.supported?(model, &1)) |> Enum.sort() ==
                 Enum.sort(unquote(supported))

        assert ModelOperation.type(model) == unquote(type)
      end
    end
  end

  describe "request plan modes" do
    test "buffered plans accept exactly the execution atoms" do
      model = probe_model()

      for operation <- @all_atoms, transport <- [:req, :finch] do
        result = RequestPlan.from_resolved(model, operation, ProbeProvider, [], transport)

        if operation in @execution_operations do
          assert {:ok, %RequestPlan{operation: ^operation, surface: :provider}} = result
        else
          assert {:error, error} = result

          assert error ==
                   %{
                     Parameter.exception(
                       parameter: "unsupported request-plan operation: #{inspect(operation)}"
                     )
                     | stacktrace: error.stacktrace
                   }
        end
      end
    end

    test "stream plans accept any operation atom, including custom stream atoms" do
      model = probe_model()

      for operation <- @all_atoms do
        assert {:ok, %RequestPlan{operation: ^operation, transport: :finch, surface: :provider}} =
                 RequestPlan.from_stream(model, operation, ProbeProvider, [])

        assert {:ok, %RequestPlan{operation: ^operation, transport: :in_process}} =
                 RequestPlan.from_resolved_stream(
                   model,
                   operation,
                   ProbeProvider,
                   [],
                   :in_process
                 )
      end
    end

    test "build/3 plans only chat and object" do
      for operation <- @all_atoms do
        result = RequestPlan.build("openai:gpt-4o", operation)

        if operation in [:chat, :object] do
          assert {:ok, %RequestPlan{operation: ^operation, provider: :openai}} = result
        else
          assert {:error, %Parameter{parameter: parameter}} = result

          assert parameter ==
                   "request planning supports only :chat and :object operations, got: #{inspect(operation)}"
        end
      end
    end
  end

  describe "tuple default schemas" do
    test "each operation accepts exactly its schema keys" do
      probe = Enum.map(all_schema_keys(), &{&1, make_ref()})

      for operation <- @all_atoms, Map.has_key?(@tuple_schemas, operation) do
        {_merged, [warning]} =
          ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(
            {:openai, "gpt-4o", probe},
            operation,
            []
          )

        assert String.starts_with?(warning, "Ignoring tuple model defaults for #{operation}: ")

        unsupported =
          Enum.filter(all_schema_keys(), &(warning =~ "#{inspect(&1)} is not accepted"))

        ambiguous =
          Enum.filter(all_schema_keys(), &(warning =~ "#{inspect(&1)} is controlled by"))

        expected_ambiguous = Map.get(@ambiguous_tuple_keys, operation, [])
        expected_keys = schema_keys(Map.fetch!(@tuple_schemas, operation).schema())

        assert ambiguous == Enum.filter(all_schema_keys(), &(&1 in expected_ambiguous)),
               inspect(operation)

        assert unsupported ==
                 Enum.reject(
                   all_schema_keys(),
                   &(&1 in expected_keys or &1 in expected_ambiguous)
                 ),
               inspect(operation)
      end
    end

    test "operations without a tuple schema raise from ModelInput.option_schema/1" do
      for operation <- @all_atoms, not Map.has_key?(@tuple_schemas, operation) do
        error =
          assert_raise FunctionClauseError, fn ->
            ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(
              {:openai, "gpt-4o", [temperature: 0.2]},
              operation,
              []
            )
          end

        assert {error.module, error.function, error.arity} ==
                 {ReqLLM.ModelInput, :option_schema, 1}
      end
    end

    test "non-tuple inputs and invalid containers never read a schema" do
      for operation <- @all_atoms do
        assert ReqLLM.ModelInput.merge_tuple_defaults_with_warnings("openai:gpt-4o", operation,
                 temperature: 0.2
               ) == {[temperature: 0.2], []}

        assert ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(
                 {:openai, "gpt-4o", :bad},
                 operation,
                 temperature: 0.2
               ) ==
                 {[temperature: 0.2],
                  [
                    "Ignoring tuple model defaults for #{operation}: the third tuple element must be a keyword list."
                  ]}
      end
    end

    test "tuple defaults keep valid values and explicit options win" do
      assert ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(
               {:openai, "gpt-4o", [return_usage: true, dimensions: 8, n: 2]},
               :embedding,
               dimensions: 4
             ) ==
               {[return_usage: true, dimensions: 4],
                [
                  "Ignoring tuple model defaults for embedding: :n is not accepted by this operation. Pass only documented embedding options; explicit call options take precedence."
                ]}
    end
  end

  describe "provider option schemas" do
    test "each operation validates against its provider base schema" do
      model = probe_model()

      for operation <- @all_atoms do
        assert {:error, %ReqLLM.Error.Unknown.Unknown{error: error}} =
                 ReqLLM.Provider.Options.process(ProbeProvider, operation, model,
                   zzz_matrix_probe: 1
                 )

        assert %NimbleOptions.ValidationError{key: [:zzz_matrix_probe]} = error
        assert valid_keys(error.message) == expected_provider_keys(operation), inspect(operation)
      end
    end

    test "embedding return_usage is a tuple default but not a provider option" do
      assert {:error, %ReqLLM.Error.Unknown.Unknown{error: %NimbleOptions.ValidationError{}}} =
               ReqLLM.Provider.Options.process(ProbeProvider, :embedding, probe_model(),
                 return_usage: true
               )

      assert {[return_usage: true], []} =
               ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(
                 {:openai, "text-embedding-3-small", [return_usage: true]},
                 :embedding,
                 []
               )
    end
  end

  describe "dispatch" do
    test "gateway operations use ProviderDispatch; all other atoms use the registry" do
      model = %LLMDB.Model{provider: :operation_matrix_unregistered, id: "m"}

      for operation <- @all_atoms, dispatch_opts <- [[], [stream: true]] do
        assert {:error, error} = Adapter.resolve(model, operation, dispatch_opts)

        if operation in @gateway_operations do
          assert {:error, expected} = ReqLLM.ProviderDispatch.get(model, operation, dispatch_opts)
          assert %{error | stacktrace: nil} == %{expected | stacktrace: nil}
          assert %Parameter{} = error
          assert Exception.message(error) =~ gateway_message(operation)
        else
          assert {:error, expected} = ReqLLM.provider(model.provider)
          assert %{error | stacktrace: nil} == %{expected | stacktrace: nil}

          assert %ReqLLM.Error.Invalid.Provider{provider: :operation_matrix_unregistered} = error
        end
      end
    end

    test "a registered provider resolves every atom except evaluation" do
      model = probe_model()

      for operation <- @all_atoms, dispatch_opts <- [[], [stream: true]] do
        result = Adapter.resolve(model, operation, dispatch_opts)

        if operation == :evaluate do
          assert {:error, error} = result

          assert Exception.message(error) ==
                   "Invalid parameter: operation_matrix_probe:probe-model does not support evaluation"
        else
          assert result == {:ok, ProbeProvider}, inspect(operation)
        end
      end
    end

    test "callers that bypass the adapter reach the same answers today" do
      for model <- [
            probe_model(),
            %LLMDB.Model{provider: :operation_matrix_unregistered, id: "m"}
          ] do
        for operation <- [:chat, :object] do
          assert normalize(Adapter.resolve(model, operation, stream: true)) ==
                   normalize(ReqLLM.ProviderDispatch.get(model, operation, stream: true))
        end

        assert normalize(Adapter.resolve(model, :image)) ==
                 normalize(ReqLLM.provider(model.provider))
      end
    end

    test "executable? maps categories to dispatch" do
      unregistered = %LLMDB.Model{provider: :operation_matrix_unregistered, id: "m"}

      assert Enum.filter(@all_atoms, &ReqLLM.ProviderDispatch.executable?(unregistered, &1)) == []

      assert Enum.reject(@all_atoms, &ReqLLM.ProviderDispatch.executable?(probe_model(), &1)) ==
               [:evaluate]
    end
  end

  describe "compatibility scenario IDs" do
    test "scenario catalog operations are the model categories" do
      assert Enum.map(ScenarioCatalog.operations(), & &1.id) == @categories
    end

    test "capability IDs map to categories, never to execution atoms" do
      by_operation =
        ScenarioCatalog.capabilities()
        |> Enum.group_by(& &1.operation, & &1.id)

      assert Map.keys(by_operation) |> Enum.sort() == Enum.sort(@categories -- [:all])

      for category <- @categories -- [:text, :all] do
        assert by_operation[category] == [Atom.to_string(category)]
      end

      assert by_operation[:text] == [
               "astra",
               "core",
               "conversation",
               "streaming",
               "tools",
               "prompt_cache",
               "objects",
               "reasoning",
               "grounding",
               "grounding_legacy",
               "multimodal_tool_result",
               "web_search",
               "web_fetch",
               "logprobs",
               "request_metadata",
               "tool_id_compat",
               "streaming_structured_output",
               "azure_streaming_structured_output",
               "compaction",
               "interactions"
             ]
    end
  end

  defp probe_model, do: %LLMDB.Model{provider: :operation_matrix_probe, id: "probe-model"}

  defp capability_model(id, attrs) do
    {input, attrs} = Keyword.pop(attrs, :in, [:text])
    {output, attrs} = Keyword.pop(attrs, :out)

    modalities = if output, do: %{input: input, output: output}, else: nil

    attrs
    |> Keyword.merge(id: id, modalities: modalities)
    |> then(&struct!(LLMDB.Model, &1))
  end

  defp all_schema_keys do
    @schema_modules
    |> Enum.flat_map(&schema_keys(&1.schema()))
    |> Enum.uniq()
  end

  defp schema_keys(%NimbleOptions{schema: fields}), do: Keyword.keys(fields)
  defp schema_keys(%Zoi.Types.Keyword{fields: fields}), do: Keyword.keys(fields)

  defp expected_provider_keys(operation) do
    case Map.fetch(@provider_schemas, operation) do
      {:ok, {module, dropped}} -> schema_keys(module.schema()) -- dropped
      :error -> schema_keys(ReqLLM.Provider.Options.generation_schema())
    end
  end

  defp valid_keys(message) do
    [_, keys] = Regex.run(~r/valid options are: (\[.*\])/s, message)
    Code.string_to_quoted!(keys)
  end

  defp gateway_message(:evaluate), do: "does not support evaluation"
  defp gateway_message(operation), do: "cannot run #{operation} through the catalog gateway"

  defp normalize({:error, error}), do: {:error, %{error | stacktrace: nil}}
  defp normalize(result), do: result
end
