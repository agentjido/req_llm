defmodule Plumbline.Api.StreamResponseTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.StreamResponse do
    @function process_stream: 1
    @spec classify(t()) :: classify_result()
    @spec close(t()) :: :ok
    @spec events(t()) :: Enumerable.t()
    @spec extract_tool_calls(t()) :: [map()]
    @spec finish_reason(t()) :: atom() | nil
    @spec images(t()) :: Enumerable.t()
    @spec process_stream(t(), keyword()) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec schema() :: Zoi.schema()
    @spec text(t()) :: String.t()
    @spec to_response(t()) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec tokens(t()) :: Enumerable.t()
    @spec tool_calls(t()) :: Enumerable.t()
    @spec usage(t()) :: map() | nil
    @struct cancel: :required,
            context: :required,
            metadata_handle: :required,
            model: :required,
            stream: :required
    @type classify_result() :: %{
            type: :final_answer | :tool_calls,
            text: String.t(),
            thinking: String.t(),
            tool_calls: [map()],
            finish_reason: atom() | nil
          }
    @type t() :: %ReqLLM.StreamResponse{
            cancel: (-> :ok),
            context: ReqLLM.Context.t(),
            metadata_handle: ReqLLM.StreamResponse.MetadataHandle.t(),
            model: LLMDB.Model.t(),
            stream: Enumerable.t()
          }
  end

  public_api ReqLLM.StreamResponse.MetadataHandle do
    @function await: 1
    @function child_spec: 1
    @spec await(t(), timeout()) :: map()
    @spec start_link((-> map())) :: {:error, term()} | {:ok, t()}
    @spec stop(t()) :: :ok
    @type t() :: pid()
  end
end
