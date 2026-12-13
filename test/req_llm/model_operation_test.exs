defmodule ReqLLM.ModelOperationTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.ModelOperation

  describe "normalize/1" do
    test "normalizes known operation strings" do
      assert ModelOperation.normalize("image") == :image
      assert ModelOperation.normalize("speech") == :speech
      assert ModelOperation.normalize("transcription") == :transcription
      assert ModelOperation.normalize("rerank") == :rerank
      assert ModelOperation.normalize("ocr") == :ocr
    end

    test "returns unknown for unsupported operation values" do
      assert ModelOperation.normalize("not-an-operation") == :unknown
      assert ModelOperation.normalize(:not_an_operation) == :unknown
      refute ModelOperation.known?(:unknown)
    end
  end

  describe "supported?/2" do
    test "selects current StepFun speech and transcription models only" do
      for provider <- [:stepfun, :stepfun_ai] do
        assert ModelOperation.supported?(model("stepaudio-3-tts", provider: provider), :speech)

        assert ModelOperation.supported?(
                 model("stepaudio-3-asr-max", provider: provider),
                 :transcription
               )

        refute ModelOperation.supported?(
                 model("stepaudio-2.5-asr-stream", provider: provider),
                 :transcription
               )

        refute ModelOperation.supported?(
                 model("stepaudio-3-gen-preview",
                   provider: provider,
                   modalities: %{input: [:text], output: [:audio]}
                 ),
                 :speech
               )

        refute ModelOperation.supported?(model("step-tts-2", provider: provider), :speech)
      end
    end

    test "classifies image models by output modality" do
      model =
        model("gpt-image-1.5", provider: :openai, modalities: %{input: [:text], output: [:image]})

      assert ModelOperation.supported?(model, :image)
      refute ModelOperation.supported?(model, :text)
    end

    test "classifies speech models by audio output" do
      model =
        model("eleven_multilingual_v2",
          provider: :elevenlabs,
          modalities: %{input: [:text], output: [:audio]}
        )

      assert ModelOperation.supported?(model, :speech)
      refute ModelOperation.supported?(model, :text)
    end

    test "classifies transcription models by audio input" do
      model =
        model("whisper-large-v3",
          provider: :groq,
          modalities: %{input: [:audio], output: [:text]}
        )

      assert ModelOperation.supported?(model, :transcription)
      refute ModelOperation.supported?(model, :text)
    end

    test "classifies OpenRouter transcription models by audio input" do
      model =
        model("openai/gpt-4o-mini-transcribe",
          provider: :openrouter,
          modalities: %{input: [:audio], output: [:text]}
        )

      assert ModelOperation.supported?(model, :transcription)
      refute ModelOperation.supported?(model, :text)
    end

    test "classifies rerank models by capability" do
      model = model("rerank-v3.5", provider: :cohere, capabilities: %{rerank: true})

      assert ModelOperation.supported?(model, :rerank)
      refute ModelOperation.supported?(model, :text)
    end

    test "classifies embeddings without treating ordinary chat as embedding" do
      embedding = model("text-embedding-3-small", capabilities: %{embeddings: %{enabled: true}})
      disabled = model("gpt-4o-mini", capabilities: %{chat: true, embeddings: %{enabled: false}})
      chat = model("gpt-4o-mini", capabilities: %{chat: true, embeddings: false})

      assert ModelOperation.supported?(embedding, :embedding)
      refute ModelOperation.supported?(disabled, :embedding)
      assert ModelOperation.supported?(disabled, :text)
      refute ModelOperation.supported?(chat, :embedding)
      assert ModelOperation.supported?(chat, :text)
    end

    test "keeps multimodal chat models in text coverage" do
      model =
        model("gemini-2.0-flash",
          capabilities: %{chat: true},
          modalities: %{input: [:text, :image, :audio], output: [:text]}
        )

      assert ModelOperation.supported?(model, :text)
      refute ModelOperation.supported?(model, :transcription)
    end

    test "keeps image-generation models out of text coverage" do
      model =
        model("gemini-2.5-flash-image",
          provider: :google,
          capabilities: %{chat: true},
          modalities: %{input: [:text, :image], output: [:text, :image]}
        )

      assert ModelOperation.supported?(model, :image)
      refute ModelOperation.supported?(model, :text)
    end

    test "keeps unsupported specialty provider models out of text coverage" do
      transcription =
        model("qwen3-asr-flash",
          provider: :alibaba,
          modalities: %{input: [:audio], output: [:text]}
        )

      speech =
        model("canopylabs/orpheus-v1-english",
          provider: :groq,
          modalities: %{input: [:text], output: [:audio]}
        )

      refute ModelOperation.supported?(transcription, :text)
      refute ModelOperation.supported?(transcription, :transcription)
      assert ModelOperation.type(transcription) == "transcription"

      refute ModelOperation.supported?(speech, :text)
      refute ModelOperation.supported?(speech, :speech)
      assert ModelOperation.type(speech) == "speech"
    end
  end

  @descriptor_table [
    {:chat, :text, {ReqLLM.Generation, :schema}, "core", true},
    {:object, :text, {ReqLLM.Generation, :schema}, "core", true},
    {:embedding, :embedding, {ReqLLM.Embedding, :schema}, "embedding", false},
    {:image, :image, {ReqLLM.Images, :schema}, "image", true},
    {:speech, :speech, {ReqLLM.Speech, :schema}, "speech", false},
    {:transcription, :transcription, {ReqLLM.Transcription, :schema}, "transcription", false},
    {:rerank, :rerank, {ReqLLM.Rerank, :schema}, "rerank", false},
    {:ocr, :ocr, {ReqLLM.OCR, :schema}, "ocr", false},
    {:video, :video, {ReqLLM.Video, :schema}, "video", false},
    {:video_query, :video, {ReqLLM.Video, :schema}, "video", false},
    {:video_upload, :video, {ReqLLM.Video, :schema}, "video", false},
    {:video_retrieve, :video, {ReqLLM.Video, :schema}, "video", false},
    {:compact, :text, {ReqLLM.Compaction, :schema}, "core", false},
    {:evaluate, nil, {ReqLLM.Evaluation, :schema}, nil, false}
  ]

  @execution_operations Enum.map(@descriptor_table, &elem(&1, 0))

  describe "execution operation descriptor" do
    test "has one entry for every execution operation in request-plan order" do
      assert ModelOperation.execution_operations() == @execution_operations
      assert Enum.map(ModelOperation.descriptors(), & &1.operation) == @execution_operations

      for operation <- @execution_operations do
        assert {:ok, %{operation: ^operation}} = ModelOperation.descriptor(operation)
      end
    end

    test "rejects operations without a descriptor" do
      assert ModelOperation.descriptor(:text) == :error
      assert ModelOperation.descriptor(:unknown) == :error
      assert_raise FunctionClauseError, fn -> ModelOperation.descriptor!(:text) end
    end

    for {operation, model_operation, schema_source, category, stream?} <-
          @descriptor_table do
      test "pins the #{operation} descriptor" do
        operation = unquote(operation)
        descriptor = ModelOperation.descriptor!(operation)

        assert descriptor.operation == operation
        assert descriptor.model_operation == unquote(model_operation)
        assert descriptor.option_schema == unquote(Macro.escape(schema_source))
        assert descriptor.evidence_category == unquote(category)
        assert descriptor.stream? == unquote(stream?)
      end
    end

    test "coarse operations are known and agree with the evidence category" do
      for %{model_operation: model_operation, evidence_category: category} <-
            ModelOperation.descriptors(),
          model_operation != nil do
        assert ModelOperation.known?(model_operation)
        assert ModelOperation.category(model_operation) == category
      end
    end

    test "schema sources are exported functions" do
      for %{option_schema: {module, function}} <- ModelOperation.descriptors() do
        assert Code.ensure_loaded?(module)
        assert function_exported?(module, function, 0)
      end
    end
  end

  describe "migrated readers" do
    test "model input option schemas equal the former literal schemas" do
      for {operation, _, {module, :schema}, _, _} <- @descriptor_table do
        assert ModelOperation.option_schema(operation) == module.schema(),
               "Unexpected schema for #{operation}"
      end
    end

    test "request plan accepts every execution operation and rejects others" do
      model = model("test-model", provider: :openai_compatible_test)

      input = %ReqLLM.RequestPlan.Input{operation: :text, model: model, input: nil, options: []}

      for operation <- @execution_operations -- [:chat, :object] do
        assert {:ok, %ReqLLM.RequestPlan{operation: ^operation}} =
                 ReqLLM.RequestPlan.from_input(
                   %{input | operation: operation},
                   __MODULE__,
                   :finch
                 )
      end

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.RequestPlan.from_input(input, __MODULE__, :finch)

      assert message == "unsupported request-plan operation: :text"
    end
  end

  defp model(id, attrs) do
    attrs
    |> Keyword.put_new(:provider, :test)
    |> Keyword.merge(id: id)
    |> Map.new()
    |> then(&struct!(LLMDB.Model, &1))
  end

  test "type uses declared capabilities before model name hints and ignores disabled flags" do
    for {caps, expected} <- [
          {%{embeddings: true, images: true}, "embedding"},
          {%{images: %{enabled: true}}, "image"},
          {%{rerank: %{"enabled" => true}}, "rerank"},
          {%{ocr: true}, "ocr"},
          {%{video: true}, "video"},
          {%{embeddings: %{"enabled" => false}}, "text"}
        ] do
      assert ModelOperation.type(%{id: "example", capabilities: caps}) == expected
    end

    for flag <- [%{enabled: false}, %{"enabled" => false}] do
      model = %LLMDB.Model{
        provider: :openai,
        id: "text-embedding-3-small",
        capabilities: %{embeddings: flag}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               ModelOperation.validate_model(model, :embedding)
    end

    refute ModelOperation.supported?(%{}, :unknown)

    assert ModelOperation.names() ==
             ModelOperation.operations() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  end
end
