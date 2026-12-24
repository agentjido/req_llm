defmodule Plumbline.Api.StreamChunkTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.StreamChunk do
    @function content_part: 1
    @function meta: 1
    @function text: 1
    @function thinking: 1
    @function tool_call: 2
    @spec content_part(ReqLLM.Message.ContentPart.t(), map()) :: t()
    @spec meta(map(), map()) :: t()
    @spec schema() :: Zoi.schema()
    @spec text(String.t(), map()) :: t()
    @spec thinking(String.t(), map()) :: t()
    @spec tool_call(String.t(), map(), map()) :: t()
    @spec validate!(t()) :: t()
    @spec validate(t()) :: {:error, String.t()} | {:ok, t()}
    @struct arguments: :optional,
            content_part: :optional,
            metadata: :optional,
            name: :optional,
            text: :optional,
            type: :required
    @type chunk_type() :: :content | :content_part | :meta | :thinking | :tool_call
    @type t() :: %ReqLLM.StreamChunk{
            arguments: map() | nil | nil,
            content_part: any() | nil | nil,
            metadata: map(),
            name: binary() | nil | nil,
            text: binary() | nil | nil,
            type: any()
          }
  end
end
