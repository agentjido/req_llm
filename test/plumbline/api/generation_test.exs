defmodule Plumbline.Api.GenerationTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Generation do
    @function generate_object!: 3
    @function generate_object: 3
    @function generate_text!: 2
    @function generate_text: 2
    @function stream_object!: 3
    @function stream_object: 3
    @function stream_text!: 2
    @function stream_text: 2
    @spec generate_object!(
            String.t() | struct() | {atom(), keyword()},
            ReqLLM.Context.prompt(),
            Zoi.Type.t() | keyword() | map(),
            keyword()
          ) :: map() | no_return()
    @spec generate_object(
            ReqLLM.generation_model_input(),
            ReqLLM.Context.prompt(),
            Zoi.Type.t() | keyword() | map(),
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec generate_text!(ReqLLM.generation_model_input(), ReqLLM.Context.prompt(), keyword()) ::
            String.t() | no_return()
    @spec generate_text(ReqLLM.generation_model_input(), ReqLLM.Context.prompt(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec schema() :: NimbleOptions.t()
    @spec stream_object!(
            ReqLLM.generation_model_input(),
            ReqLLM.Context.prompt(),
            Zoi.Type.t() | keyword(),
            keyword()
          ) :: Enumerable.t() | no_return()
    @spec stream_object(
            ReqLLM.generation_model_input(),
            ReqLLM.Context.prompt(),
            Zoi.Type.t() | keyword(),
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
    @spec stream_text!(ReqLLM.generation_model_input(), ReqLLM.Context.prompt(), keyword()) ::
            Enumerable.t() | no_return()
    @spec stream_text(ReqLLM.generation_model_input(), ReqLLM.Context.prompt(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
  end
end
