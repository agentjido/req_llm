defmodule Plumbline.Api.EmbeddingTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Embedding do
    @function embed: 2
    @spec embed(ReqLLM.model_input(), [input()] | input_part(), keyword()) ::
            {:error, term()} | {:ok, [[float()]] | [float()] | map()}
    @spec schema() :: NimbleOptions.t()
    @spec supported_models() :: [String.t()]
    @spec validate_model(ReqLLM.model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @type input() :: [input_part()] | input_part()
    @type input_part() :: ReqLLM.Message.ContentPart.t() | String.t()
  end
end
