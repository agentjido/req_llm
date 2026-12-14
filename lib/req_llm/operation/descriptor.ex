defmodule ReqLLM.Operation.Descriptor do
  @moduledoc false

  @definitions [
    {:chat, :text, ReqLLM.Generation, true},
    {:object, :text, ReqLLM.Generation, true},
    {:embedding, :embedding, ReqLLM.Embedding, false},
    {:image, :image, ReqLLM.Images, true},
    {:speech, :speech, ReqLLM.Speech, false},
    {:transcription, :transcription, ReqLLM.Transcription, false},
    {:rerank, :rerank, ReqLLM.Rerank, false},
    {:ocr, :ocr, ReqLLM.OCR, false},
    {:video, :video, ReqLLM.Video, false},
    {:video_query, :video, ReqLLM.Video, false},
    {:video_upload, :video, ReqLLM.Video, false},
    {:video_retrieve, :video, ReqLLM.Video, false},
    {:compact, :text, ReqLLM.Compaction, false},
    {:evaluate, nil, ReqLLM.Evaluation, false}
  ]

  @capabilities for {_, name, _, _} <- @definitions, name != nil, uniq: true, do: name
  @operations @capabilities ++ [:all]
  @operation_map Map.new(@operations, &{Atom.to_string(&1), &1})
  @categories Map.new(@capabilities, fn
                :text -> {:text, "core"}
                name -> {name, Atom.to_string(name)}
              end)

  @execution_descriptors Enum.map(@definitions, fn {op, capability, schema, stream?} ->
                           %{
                             operation: op,
                             model_operation: capability,
                             option_schema: {schema, :schema},
                             evidence_category: @categories[capability],
                             stream?: stream?
                           }
                         end)
  @execution_operations Enum.map(@execution_descriptors, & &1.operation)
  @descriptor_map Map.new(@execution_descriptors, &{&1.operation, &1})

  @type t :: %{
          operation: atom(),
          model_operation: atom() | nil,
          option_schema: {module(), atom()},
          evidence_category: String.t() | nil,
          stream?: boolean()
        }

  @spec execution_operations() :: [atom()]
  def execution_operations, do: @execution_operations

  @spec all() :: [t()]
  def all, do: @execution_descriptors

  @spec fetch(atom()) :: {:ok, t()} | :error
  def fetch(operation), do: Map.fetch(@descriptor_map, operation)

  @spec fetch!(atom()) :: t()
  def fetch!(operation) when is_map_key(@descriptor_map, operation),
    do: Map.fetch!(@descriptor_map, operation)

  @spec option_schema(atom()) :: term()
  def option_schema(operation) do
    {module, function} = fetch!(operation).option_schema
    apply(module, function, [])
  end

  @spec model_operations() :: [atom()]
  def model_operations, do: @operations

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

  @spec category(atom()) :: String.t()
  def category(operation), do: Map.get(@categories, operation, "core")

  @spec config_key(atom()) :: atom()
  def config_key(:all), do: :sample_text_models
  def config_key(operation), do: :"sample_#{operation}_models"
end
