if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.ReqLLM.StreamChunkTest do
    use Plumbline.APICase, async: true

    public_api ReqLLM.StreamChunk do
      @struct [
        arguments: :optional,
        content_part: :optional,
        metadata: :optional,
        name: :optional,
        text: :optional,
        type: :required
      ]
      @type chunk_type() :: :content | :content_part | :thinking | :tool_call | :meta
      @type t() :: %ReqLLM.StreamChunk{
              arguments: nil | nil | map(),
              content_part: nil | nil | any(),
              metadata: map(),
              name: nil | nil | binary(),
              text: nil | nil | binary(),
              type: any()
            }
      @function content_part: 1
      @spec content_part(ReqLLM.Message.ContentPart.t(), map()) :: t()
      @function meta: 1
      @spec meta(map(), map()) :: t()
      @function schema: 0
      @function text: 1
      @spec text(String.t(), map()) :: t()
      @function thinking: 1
      @spec thinking(String.t(), map()) :: t()
      @function tool_call: 2
      @spec tool_call(String.t(), map(), map()) :: t()
      @spec validate(t()) :: {:ok, t()} | {:error, String.t()}
      @spec validate!(t()) :: t()
    end
  end
end
