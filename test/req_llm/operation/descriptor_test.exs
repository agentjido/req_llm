defmodule ReqLLM.Operation.DescriptorTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.Operation.Descriptor

  describe "normalize/1" do
    test "normalizes known operation strings" do
      assert Descriptor.normalize("image") == :image
      assert Descriptor.normalize("speech") == :speech
      assert Descriptor.normalize("transcription") == :transcription
      assert Descriptor.normalize("rerank") == :rerank
      assert Descriptor.normalize("ocr") == :ocr
    end

    test "returns unknown for unsupported operation values" do
      assert Descriptor.normalize("not-an-operation") == :unknown
      assert Descriptor.normalize(:not_an_operation) == :unknown
      refute Descriptor.known?(:unknown)
    end
  end

  test "model operations retain their catalog order and names" do
    operations = ~w(text embedding image speech transcription rerank ocr video all)a
    assert Descriptor.model_operations() == operations
    assert Descriptor.names() == Enum.sort(Enum.map(operations, &Atom.to_string/1))
    for op <- [:unknown, :all, nil], do: assert(Descriptor.category(op) == "core")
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
      assert Descriptor.execution_operations() == @execution_operations
      assert Enum.map(Descriptor.all(), & &1.operation) == @execution_operations

      for operation <- @execution_operations do
        assert {:ok, %{operation: ^operation}} = Descriptor.fetch(operation)
      end
    end

    test "rejects operations without a descriptor" do
      assert Descriptor.fetch(:text) == :error
      assert Descriptor.fetch(:unknown) == :error
      assert_raise FunctionClauseError, fn -> Descriptor.fetch!(:text) end
    end

    for {operation, model_operation, schema_source, category, stream?} <-
          @descriptor_table do
      test "pins the #{operation} descriptor" do
        operation = unquote(operation)
        descriptor = Descriptor.fetch!(operation)

        assert descriptor.operation == operation
        assert descriptor.model_operation == unquote(model_operation)
        assert descriptor.option_schema == unquote(Macro.escape(schema_source))
        assert descriptor.evidence_category == unquote(category)
        assert descriptor.stream? == unquote(stream?)
      end
    end

    test "coarse operations are known and agree with the evidence category" do
      for %{model_operation: model_operation, evidence_category: category} <-
            Descriptor.all(),
          model_operation != nil do
        assert Descriptor.known?(model_operation)
        assert Descriptor.category(model_operation) == category
      end
    end

    test "schema sources are exported functions" do
      for %{option_schema: {module, function}} <- Descriptor.all() do
        assert Code.ensure_loaded?(module)
        assert function_exported?(module, function, 0)
      end
    end
  end

  describe "migrated readers" do
    test "model input option schemas equal the former literal schemas" do
      for {operation, _, {module, :schema}, _, _} <- @descriptor_table do
        assert Descriptor.option_schema(operation) == module.schema(),
               "Unexpected schema for #{operation}"
      end
    end

    test "request plan accepts every execution operation and rejects others" do
      model = %LLMDB.Model{provider: :openai_compatible_test, id: "test-model"}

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
end
