defmodule ReqLLM.Response.MediaCapture do
  @moduledoc false

  @derive {Inspect, only: []}
  @derive {Jason.Encoder, only: []}
  defstruct reversed: [], seen: MapSet.new()

  @type entry :: {ReqLLM.Message.ContentPart.t(), map()}
  @type t :: %__MODULE__{reversed: [entry()], seen: MapSet.t()}
  @typep chunks :: [ReqLLM.StreamChunk.t()]

  @spec new(keyword() | map()) :: t() | nil
  def new(opts) do
    if opts[:capture_generated_media] == true, do: %__MODULE__{}
  end

  @spec add(t(), ReqLLM.Message.ContentPart.t(), map()) :: t()
  def add(capture, part, origin) do
    %{capture | reversed: [{part, origin} | capture.reversed]}
  end

  @spec put(map(), t() | nil) :: map()
  def put(meta, %__MODULE__{reversed: [_ | _]} = capture),
    do: Map.put(meta, :req_llm_media, capture)

  def put(meta, _), do: meta

  @spec strip(map()) :: map()
  def strip(%{req_llm_media: %__MODULE__{}} = meta), do: Map.delete(meta, :req_llm_media)
  def strip(meta), do: meta

  @spec entries(map()) :: [entry()]
  def entries(%{req_llm_media: %__MODULE__{reversed: reversed}}), do: Enum.reverse(reversed)
  def entries(_), do: []

  @spec emit(chunks(), t(), t()) :: chunks()
  def emit(chunks, previous, current) when previous == current, do: chunks

  def emit(chunks, _, current) do
    [ReqLLM.StreamChunk.meta(%{req_llm_media: current}) | chunks]
  end
end
