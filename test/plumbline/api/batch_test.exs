defmodule Plumbline.Api.BatchTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Batch do
    @function cancel: 1
    @function encode_jsonl: 2
    @function status: 1
    @spec cancel(ReqLLM.Batch.Job.t(), keyword()) :: :ok | {:error, term()}
    @spec decode_jsonl(ReqLLM.static_model_input(), Enumerable.t()) ::
            {:error, term()} | {:ok, Enumerable.t()}
    @spec encode_jsonl(ReqLLM.static_model_input(), Enumerable.t(), keyword()) ::
            {:error, term()} | {:ok, iodata()}
    @spec status(ReqLLM.Batch.Job.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Batch.Job.t()}
    @spec submit(ReqLLM.static_model_input(), term(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Batch.Job.t()}
    @spec supported?(ReqLLM.static_model_input()) :: boolean()
    @type record_entry() :: {String.t(), ReqLLM.Context.prompt()}
    @type result() :: {String.t() | nil, {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}}
  end

  public_api ReqLLM.Batch.Adapter do
    @callback cancel(ReqLLM.Batch.Job.t(), keyword()) :: :ok | {:error, term()}
    @callback decode_jsonl(LLMDB.Model.t(), Enumerable.t()) ::
                {:error, term()} | {:ok, Enumerable.t()}
    @callback encode_jsonl(LLMDB.Model.t(), Enumerable.t(), keyword()) ::
                {:error, term()} | {:ok, iodata()}
    @callback status(ReqLLM.Batch.Job.t(), keyword()) ::
                {:error, term()} | {:ok, ReqLLM.Batch.Job.t()}
    @callback submit(LLMDB.Model.t(), term(), keyword()) ::
                {:error, term()} | {:ok, ReqLLM.Batch.Job.t()}
    @optional_callbacks cancel: 2
    @optional_callbacks decode_jsonl: 2
    @optional_callbacks encode_jsonl: 3
  end

  public_api ReqLLM.Batch.Job do
    @struct id: :required,
            message: :optional,
            output: :optional,
            provider: :required,
            status: :optional
    @type t() :: %ReqLLM.Batch.Job{
            id: String.t(),
            message: String.t() | nil,
            output: String.t() | nil,
            provider: atom(),
            status: String.t() | nil
          }
  end
end
