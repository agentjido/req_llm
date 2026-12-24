defmodule Plumbline.Api.RouterTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Router do
    @callback resolve(t(), ReqLLM.Router.Request.t()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @spec implementation?(term()) :: boolean()
    @spec resolve(t(), ReqLLM.Router.Request.t()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @type t() :: struct()
  end

  public_api ReqLLM.Router.Request do
    @function new: 1
    @spec new(ReqLLM.Context.prompt(), keyword()) :: {:error, term()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct context: :required, routing_context: :optional
    @type routing_context() :: map()
    @type t() :: %ReqLLM.Router.Request{
            context: ReqLLM.Context.t(),
            routing_context: routing_context()
          }
  end
end
