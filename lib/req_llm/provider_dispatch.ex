defmodule ReqLLM.ProviderDispatch do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Providers.CatalogGateway

  @spec get(LLMDB.Model.t(), :chat | :object | :rerank | :transcription | :evaluate, keyword()) ::
          {:ok, module()} | {:error, Exception.t()}
  def get(model, operation, opts \\ [])

  def get(%LLMDB.Model{} = model, :evaluate, opts) do
    ReqLLM.Evaluation.Execution.resolve(model, opts)
  end

  def get(%LLMDB.Model{} = model, operation, opts) do
    case ReqLLM.Providers.get(model.provider) do
      {:ok, provider_module} ->
        {:ok, provider_module}

      {:error, _} ->
        case CatalogGateway.contract(model, operation, opts) do
          {:ok, _contract} -> {:ok, CatalogGateway}
          {:error, error} -> {:error, error}
        end
    end
  end

  @doc false
  @spec executable?(LLMDB.Model.t(), atom()) :: boolean()
  def executable?(model, operation \\ :text)

  def executable?(%LLMDB.Model{} = model, operation)
      when operation in [:transcription, :evaluate],
      do: match?({:ok, _}, get(model, operation))

  def executable?(%LLMDB.Model{} = model, operation) do
    case ReqLLM.Providers.get(model.provider) do
      {:ok, _module} -> true
      {:error, _} when operation in [:text, :all] -> match?({:ok, _}, get(model, :chat))
      {:error, _} -> false
    end
  end

  @spec unsupported(LLMDB.Model.t(), atom(), String.t()) :: {:error, Exception.t()}
  def unsupported(model, operation, reason) do
    {:error,
     Parameter.exception(
       parameter:
         "#{model.provider}:#{model.id} cannot run #{operation} through the catalog gateway: #{reason}"
     )}
  end
end
