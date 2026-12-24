defmodule Plumbline.Api.EvaluationTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Evaluation do
    @function evaluate!: 3
    @function evaluate: 3
    @spec evaluate!(ReqLLM.model_input(), state(), map(), keyword()) ::
            ReqLLM.Response.t() | no_return()
    @spec evaluate(ReqLLM.model_input(), state(), map(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec models() :: [String.t()]
    @type state() :: ReqLLM.Context.t() | String.t() | list() | map()
  end
end
