defmodule Plumbline.Api.CacheTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Cache do
    @callback delete(key :: term(), opts :: keyword() | map()) :: :ok | {:error, term()}
    @callback generate_key(
                model :: LLMDB.Model.t(),
                request :: request(),
                opts :: keyword() | map()
              ) ::
                term()
    @callback get(key :: term(), opts :: keyword() | map()) ::
                {:error, term()} | {:ok, ReqLLM.Response.t()}
    @callback put(
                key :: term(),
                value :: ReqLLM.Response.t(),
                ttl :: nil | non_neg_integer(),
                opts :: keyword() | map()
              ) :: :ok | {:error, term()}
    @function fetch: 4
    @spec cache_opts(keyword()) :: keyword() | map()
    @spec fetch(LLMDB.Model.t(), :chat | :object, ReqLLM.Context.t(), keyword(), map() | nil) ::
            {:hit, ReqLLM.Response.t(), %{backend: module(), key: term()}}
            | {:miss, %{backend: module(), key: term()} | nil}
    @spec request_opts(keyword()) :: keyword()
    @spec store(%{backend: module(), key: term()} | nil, ReqLLM.Response.t(), keyword()) ::
            ReqLLM.Response.t()
    @spec stream_response(ReqLLM.Response.t(), LLMDB.Model.t(), ReqLLM.Context.t()) ::
            ReqLLM.StreamResponse.t()
    @type request() :: %{
            operation: :chat | :object,
            context: ReqLLM.Context.t(),
            schema: map() | nil
          }
  end
end
