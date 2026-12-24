defmodule Plumbline.Api.RerankResponseTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.RerankResponse do
    @struct id: :optional, meta: :optional, model: :optional, query: :optional, results: :optional
    @type result_item() :: %{
            index: non_neg_integer(),
            relevance_score: float(),
            document: String.t()
          }
    @type t() :: %ReqLLM.RerankResponse{
            id: String.t() | nil,
            meta: map() | nil,
            model: String.t() | nil,
            query: String.t(),
            results: [result_item()]
          }
  end
end
