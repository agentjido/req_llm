defmodule ReqLLM.Providers.Anthropic.Shared do
  @moduledoc false

  @doc false
  def get_option(options, key, default \\ nil)

  def get_option(options, key, default) when is_list(options) do
    Keyword.get(options, key, default)
  end

  def get_option(options, key, default) when is_map(options) do
    Map.get(options, key, default)
  end

  @doc false
  def get_api_model_id(%LLMDB.Model{provider_model_id: api_id}) when not is_nil(api_id),
    do: api_id

  def get_api_model_id(%LLMDB.Model{id: id}), do: id
end
