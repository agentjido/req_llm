defmodule Plumbline.Api.RerankTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Rerank do
    @function rerank!: 1
    @function rerank: 1
    @spec rerank!(ReqLLM.model_input(), keyword()) :: ReqLLM.RerankResponse.t() | no_return()
    @spec rerank(ReqLLM.model_input(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.RerankResponse.t()}
    @spec schema() :: NimbleOptions.t()
    @spec validate_model(ReqLLM.model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
  end
end
