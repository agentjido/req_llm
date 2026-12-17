if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.ReqLLM.Router.RequestTest do
    use Plumbline.APICase, async: true

    public_api ReqLLM.Router.Request do
      @struct [context: :required, routing_context: :optional]
      @type routing_context() :: map()
      @type t() :: %ReqLLM.Router.Request{
              context: ReqLLM.Context.t(),
              routing_context: routing_context()
            }
      @function new: 1
      @spec new(ReqLLM.Context.prompt(), keyword()) :: {:ok, t()} | {:error, term()}
      @spec schema() :: Zoi.schema()
    end
  end
end
