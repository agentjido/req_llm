defmodule ReqLLM.ModelOperation do
  @moduledoc false

  alias ReqLLM.Provider.Declarations

  @operations ~w(text embedding image speech transcription rerank ocr video all)a
  @operation_map for operation <- @operations,
                     into: %{},
                     do: {Atom.to_string(operation), operation}

  @execution_descriptors [
    %{
      operation: :chat,
      model_operation: :text,
      option_schema: {ReqLLM.Generation, :schema},
      evidence_category: "core",
      runtime_actions: [:prepare_execute, :stream],
      result_owner: ReqLLM.Generation,
      result_policy: :response,
      stream_result_policy: :stream_response
    },
    %{
      operation: :object,
      model_operation: :text,
      option_schema: {ReqLLM.Generation, :schema},
      evidence_category: "core",
      runtime_actions: [:prepare_execute, :prepare_stream],
      result_owner: ReqLLM.Generation,
      result_policy: :object_response,
      stream_result_policy: :object_stream_response
    },
    %{
      operation: :embedding,
      model_operation: :embedding,
      option_schema: {ReqLLM.Embedding, :schema},
      evidence_category: "embedding",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Embedding,
      result_policy: :embedding_vectors,
      stream_result_policy: nil
    },
    %{
      operation: :image,
      model_operation: :image,
      option_schema: {ReqLLM.Images, :schema},
      evidence_category: "image",
      runtime_actions: [:execute, :stream],
      result_owner: ReqLLM.Images,
      result_policy: :image_response,
      stream_result_policy: :stream_response
    },
    %{
      operation: :speech,
      model_operation: :speech,
      option_schema: {ReqLLM.Speech, :schema},
      evidence_category: "speech",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Speech,
      result_policy: :speech_result,
      stream_result_policy: nil
    },
    %{
      operation: :transcription,
      model_operation: :transcription,
      option_schema: {ReqLLM.Transcription, :schema},
      evidence_category: "transcription",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Transcription,
      result_policy: :transcription_result,
      stream_result_policy: nil
    },
    %{
      operation: :rerank,
      model_operation: :rerank,
      option_schema: {ReqLLM.Rerank, :schema},
      evidence_category: "rerank",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Rerank,
      result_policy: :rerank_response,
      stream_result_policy: nil
    },
    %{
      operation: :ocr,
      model_operation: :ocr,
      option_schema: {ReqLLM.OCR, :schema},
      evidence_category: "ocr",
      runtime_actions: [:execute],
      result_owner: ReqLLM.OCR,
      result_policy: :ocr_result,
      stream_result_policy: nil
    },
    %{
      operation: :video,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_task,
      stream_result_policy: nil
    },
    %{
      operation: :video_query,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute, :poll],
      result_owner: ReqLLM.Video,
      result_policy: :video_task,
      stream_result_policy: nil
    },
    %{
      operation: :video_upload,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_file,
      stream_result_policy: nil
    },
    %{
      operation: :video_retrieve,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_content,
      stream_result_policy: nil
    },
    %{
      operation: :compact,
      model_operation: :text,
      option_schema: {ReqLLM.Compaction, :schema},
      evidence_category: "core",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Compaction,
      result_policy: :compaction_response,
      stream_result_policy: nil
    },
    %{
      operation: :evaluate,
      model_operation: nil,
      option_schema: {ReqLLM.Evaluation, :schema},
      evidence_category: nil,
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Evaluation,
      result_policy: :evaluation_result,
      stream_result_policy: nil
    }
  ]
  @execution_operations Enum.map(@execution_descriptors, & &1.operation)
  @descriptor_map Map.new(@execution_descriptors, &{&1.operation, &1})

  @type runtime_action :: :execute | :prepare_execute | :stream | :prepare_stream | :poll

  @type descriptor :: %{
          operation: atom(),
          model_operation: atom() | nil,
          option_schema: {module(), atom()},
          evidence_category: String.t() | nil,
          runtime_actions: [runtime_action()],
          result_owner: module(),
          result_policy: atom(),
          stream_result_policy: atom() | nil
        }

  @doc false
  @spec execution_operations() :: [atom()]
  def execution_operations, do: @execution_operations

  @doc false
  @spec descriptors() :: [descriptor()]
  def descriptors, do: @execution_descriptors

  @doc false
  @spec descriptor(atom()) :: {:ok, descriptor()} | :error
  def descriptor(operation), do: Map.fetch(@descriptor_map, operation)

  @doc false
  @spec descriptor!(atom()) :: descriptor()
  def descriptor!(operation) when is_map_key(@descriptor_map, operation),
    do: Map.fetch!(@descriptor_map, operation)

  @doc false
  @spec option_schema(atom()) :: term()
  def option_schema(operation) do
    {module, function} = descriptor!(operation).option_schema
    apply(module, function, [])
  end

  @doc false
  @spec runtime_actions(atom()) :: [runtime_action()]
  def runtime_actions(operation), do: descriptor!(operation).runtime_actions

  @doc false
  @spec result_policy(atom()) :: {module(), atom()}
  def result_policy(operation) do
    descriptor = descriptor!(operation)
    {descriptor.result_owner, descriptor.result_policy}
  end

  @doc false
  @spec stream_result_policy(atom()) :: {module(), atom()} | nil
  def stream_result_policy(operation) do
    case descriptor!(operation) do
      %{stream_result_policy: nil} -> nil
      descriptor -> {descriptor.result_owner, descriptor.stream_result_policy}
    end
  end

  @spec operations() :: [atom()]
  def operations, do: @operations

  @spec known?(atom()) :: boolean()
  def known?(operation), do: operation in @operations

  @spec names() :: [String.t()]
  def names, do: Map.keys(@operation_map) |> Enum.sort()

  @spec normalize(atom() | String.t() | nil) :: atom()
  def normalize(nil), do: :text
  def normalize(operation) when operation in @operations, do: operation
  def normalize(operation) when is_atom(operation), do: :unknown

  def normalize(operation) when is_binary(operation) do
    Map.get(@operation_map, String.downcase(String.trim(operation)), :unknown)
  end

  @spec supported?(LLMDB.Model.t() | map(), atom()) :: boolean()
  def supported?(_model, :all), do: true
  def supported?(model, :embedding), do: embedding?(model)
  def supported?(model, :image), do: image?(model)
  def supported?(model, :speech), do: speech?(model)
  def supported?(model, :transcription), do: transcription?(model)
  def supported?(model, :rerank), do: rerank?(model)
  def supported?(model, :ocr), do: ocr?(model)
  def supported?(model, :video), do: video?(model)
  def supported?(model, :text), do: text?(model)
  def supported?(_model, _operation), do: false

  @spec supported_models(atom()) :: [String.t()]
  def supported_models(operation) do
    ReqLLM.Providers.list()
    |> Enum.flat_map(fn provider ->
      provider
      |> LLMDB.models()
      |> Enum.filter(&supported?(&1, operation))
      |> Enum.map(&LLMDB.Model.spec/1)
    end)
  end

  @spec validate_model(ReqLLM.model_input(), atom()) ::
          {:ok, LLMDB.Model.t()} | {:error, term()}
  def validate_model(%LLMDB.Model{} = model, operation) do
    validate_resolved_model(model, operation)
  end

  def validate_model(model_spec, operation) do
    case ReqLLM.model(model_spec) do
      {:ok, model} -> validate_resolved_model(model, operation)
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec validate_resolved_model(LLMDB.Model.t(), atom()) ::
          {:ok, LLMDB.Model.t()} | {:error, term()}
  def validate_resolved_model(%LLMDB.Model{} = model, operation) do
    case ReqLLM.Provider.Adapter.resolve(model, operation) do
      {:ok, _provider_module} ->
        if capable_for_validation?(model, operation) do
          {:ok, model}
        else
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter: unsupported_model_message(LLMDB.Model.spec(model), operation)
           )}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec category(atom()) :: String.t()
  def category(:embedding), do: "embedding"
  def category(:image), do: "image"
  def category(:speech), do: "speech"
  def category(:transcription), do: "transcription"
  def category(:rerank), do: "rerank"
  def category(:ocr), do: "ocr"
  def category(:video), do: "video"
  def category(_operation), do: "core"

  @spec config_key(atom()) :: atom()
  def config_key(:all), do: :sample_text_models
  def config_key(operation), do: :"sample_#{operation}_models"

  @spec type(LLMDB.Model.t() | map()) :: String.t()
  def type(model) do
    cond do
      embedding?(model) -> "embedding"
      image_model?(model) -> "image"
      speech_model?(model) -> "speech"
      transcription_model?(model) -> "transcription"
      rerank_model?(model) -> "rerank"
      ocr_model?(model) -> "ocr"
      video_model?(model) -> "video"
      true -> "text"
    end
  end

  defp text?(model) do
    chat_enabled?(model) and
      not embedding?(model) and
      not image_model?(model) and
      not speech_model?(model) and
      not transcription_model?(model) and
      not rerank_model?(model) and
      not ocr_model?(model) and
      not video_model?(model)
  end

  defp chat_enabled?(model) do
    case capability(model, [:chat]) do
      false -> false
      _ -> modality?(model, :output, :text) or not image?(model)
    end
  end

  defp embedding?(model) do
    capability_present?(model, [:embeddings]) or
      field(model, :type) == "embedding" or
      modality?(model, :output, :embedding)
  end

  defp image?(model) do
    provider?(model, :image) and image_model?(model)
  end

  defp speech?(model) do
    provider?(model, :speech) and speech_model?(model) and
      operation_model?(model, :speech)
  end

  defp transcription?(model) do
    provider?(model, :transcription) and transcription_model?(model) and
      operation_model?(model, :transcription)
  end

  defp operation_model?(model, operation) do
    case declaring_module(model, :resolved_operation_model_ids, 1) do
      {:ok, provider_module} ->
        id = field(model, :provider_model_id) || field(model, :id)
        id in provider_module.resolved_operation_model_ids(operation)

      :error ->
        true
    end
  end

  defp rerank?(model) do
    provider?(model, :rerank) and rerank_model?(model)
  end

  defp ocr?(model) do
    ocr_host?(field(model, :provider)) and ocr_model?(model)
  end

  defp video?(model) do
    provider?(model, :video) and video_model?(model)
  end

  defp image_model?(model) do
    capability_truthy?(model, [:images]) or
      id_contains?(model, ["image", "imagen", "dall-e"]) or
      (modality?(model, :output, :image) and not modality?(model, :output, :text))
  end

  defp speech_model?(model) do
    (modality?(model, :input, :text) and modality?(model, :output, :audio) and
       not modality?(model, :output, :text)) or
      id_contains?(model, ["tts", "eleven", "orpheus"])
  end

  defp transcription_model?(model) do
    (modality?(model, :input, :audio) and modality?(model, :output, :text) and
       not modality?(model, :input, :text)) or
      id_contains?(model, ["whisper", "scribe", "asr", "transcribe"])
  end

  defp rerank_model?(model) do
    capability_truthy?(model, [:rerank]) or id_contains?(model, ["rerank"])
  end

  defp ocr_model?(model) do
    family = field(model, :family) || get_path(model, [:extra, :family])

    capability_truthy?(model, [:ocr]) or
      family == "mistral-ocr" or
      id_contains?(model, ["ocr"])
  end

  defp capable_for_validation?(model, :embedding) do
    embedding?(model) or
      (not capability_disabled?(model, [:embeddings]) and id_contains?(model, ["embedding"]))
  end

  defp capable_for_validation?(model, :image), do: image_model?(model)

  defp capable_for_validation?(model, :rerank) do
    capability_truthy?(model, [:rerank]) or declared_rerank_model?(model)
  end

  defp capable_for_validation?(model, operation), do: supported?(model, operation)

  defp declared_rerank_model?(model) do
    case declaring_module(model, :resolved_rerank_model?, 1) do
      {:ok, provider_module} ->
        id = to_string(field(model, :provider_model_id) || field(model, :id) || "")
        provider_module.resolved_rerank_model?(id)

      :error ->
        false
    end
  end

  defp capability_disabled?(model, path) do
    case capability(model, path) do
      false -> true
      %{enabled: false} -> true
      %{"enabled" => false} -> true
      _other -> false
    end
  end

  defp unsupported_model_message(model_string, :embedding),
    do: "model: #{model_string} does not support embedding operations"

  defp unsupported_model_message(model_string, :image),
    do: "model: #{model_string} does not appear to support image generation"

  defp unsupported_model_message(model_string, :rerank),
    do: "model: #{model_string} does not support reranking operations"

  defp unsupported_model_message(model_string, :ocr),
    do: "model: #{model_string} does not support OCR operations"

  defp unsupported_model_message(model_string, :video),
    do: "model: #{model_string} does not appear to support video generation"

  defp unsupported_model_message(model_string, operation),
    do: "model: #{model_string} does not support #{operation} operations"

  defp video_model?(model) do
    capability_truthy?(model, [:video]) or
      id_contains?(model, ["hailuo", "h3", "video"]) or
      (modality?(model, :output, :video) and not modality?(model, :output, :text))
  end

  defp capability_present?(model, path) do
    case capability(model, path) do
      nil -> false
      false -> false
      %{enabled: false} -> false
      %{"enabled" => false} -> false
      _ -> true
    end
  end

  defp capability_truthy?(model, path) do
    case capability(model, path) do
      true -> true
      %{enabled: true} -> true
      %{"enabled" => true} -> true
      _ -> false
    end
  end

  defp capability(model, path) do
    model
    |> field(:capabilities)
    |> get_path(path)
  end

  defp modality?(model, direction, modality) do
    model
    |> field(:modalities)
    |> map_value(direction)
    |> List.wrap()
    |> Enum.any?(&(to_string(&1) == to_string(modality)))
  end

  defp id_contains?(model, needles) do
    id =
      (field(model, :provider_model_id) || field(model, :id) || "")
      |> to_string()
      |> String.downcase()

    Enum.any?(needles, &String.contains?(id, &1))
  end

  defp provider?(model, operation) do
    case declaring_module(model, :resolved_model_operations, 0) do
      {:ok, provider_module} -> operation in provider_module.resolved_model_operations()
      :error -> false
    end
  end

  defp declaring_module(model, name, arity) do
    model
    |> field(:provider)
    |> to_string()
    |> Declarations.first_party_named(name, arity)
  end

  defp ocr_host?(provider) do
    case Declarations.first_party(provider, :resolved_ocr_host?, 0) do
      {:ok, provider_module} -> provider_module.resolved_ocr_host?()
      :error -> false
    end
  end

  defp get_path(nil, _path), do: nil

  defp get_path(value, []) do
    value
  end

  defp get_path(value, [key | rest]) do
    value
    |> map_value(key)
    |> get_path(rest)
  end

  defp field(%LLMDB.Model{} = model, key), do: Map.get(model, key)
  defp field(%{} = model, key), do: map_value(model, key)
  defp field(_model, _key), do: nil

  defp map_value(%{} = map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp map_value(_value, _key), do: nil
end
