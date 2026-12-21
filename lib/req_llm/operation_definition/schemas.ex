defmodule ReqLLM.OperationDefinition.Schemas do
  @moduledoc false

  @doc """
  Returns the option schema for a family named by `ReqLLM.OperationDefinition`.

  This module is separate so that modules reading the operation definition at
  compile time do not depend on the option modules, which depend on them.
  """
  @spec fetch(atom()) :: NimbleOptions.t() | struct()
  def fetch(:generation), do: ReqLLM.Provider.Options.generation_schema()
  def fetch(:embedding), do: ReqLLM.Embedding.schema()
  def fetch(:image), do: ReqLLM.Images.schema()
  def fetch(:speech), do: ReqLLM.Speech.schema()
  def fetch(:transcription), do: ReqLLM.Transcription.schema()
  def fetch(:rerank), do: ReqLLM.Rerank.schema()
  def fetch(:ocr), do: ReqLLM.OCR.schema()
  def fetch(:video), do: ReqLLM.Video.schema()
  def fetch(:compact), do: ReqLLM.Compaction.schema()
  def fetch(:evaluate), do: ReqLLM.Evaluation.schema()
end
