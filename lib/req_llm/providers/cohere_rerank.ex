defmodule ReqLLM.Providers.CohereRerank do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  @spec build_body(atom(), LLMDB.Model.t(), term(), keyword()) :: map()
  def build_body(_operation, %LLMDB.Model{} = model, input, opts) do
    query =
      case input do
        %{query: q} -> q
        _other -> opts[:query]
      end

    documents =
      case input do
        %{documents: docs} -> docs
        _other -> opts[:documents]
      end

    %{
      model: opts[:model] || model.provider_model_id || model.id,
      query: query,
      documents: documents
    }
    |> maybe_put(:top_n, opts[:top_n])
    |> maybe_put(:max_tokens_per_doc, opts[:max_tokens_per_doc])
    |> maybe_put(:priority, opts[:priority])
  end

  @spec extract_usage(term()) :: {:ok, map()} | {:error, term()}
  def extract_usage(%{"meta" => meta}) when is_map(meta) do
    tokens = Map.get(meta, "tokens") || %{}
    billed_units = Map.get(meta, "billed_units") || %{}
    search_units = Map.get(billed_units, "search_units")

    usage =
      tokens
      |> maybe_put(:billed_units, billed_units)
      |> maybe_put(:search_units, search_units)

    if usage == %{}, do: {:error, :no_usage_found}, else: {:ok, usage}
  end

  def extract_usage(_body), do: {:error, :invalid_body}
end
