defmodule Plumbline.Api.SchemaTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Schema do
    @spec apply_property_ordering(term()) :: term()
    @spec compile(any() | keyword() | map() | struct()) ::
            {:error, ReqLLM.Error.t()}
            | {:ok,
               %{
                 :schema => keyword() | map(),
                 :compiled => NimbleOptions.t() | nil,
                 optional(:validate) => (term() -> term())
               }}
    @spec nimble_type_to_json_schema(atom() | tuple(), keyword()) :: map()
    @spec run_validator((term() -> term()) | nil, term()) ::
            {:error, ReqLLM.Error.t()} | {:ok, term()}
    @spec to_anthropic_format(ReqLLM.Tool.t()) :: map()
    @spec to_bedrock_converse_format(ReqLLM.Tool.t()) :: map()
    @spec to_google_format(ReqLLM.Tool.t()) :: map()
    @spec to_json(keyword() | map() | struct()) :: map()
    @spec to_openai_format(ReqLLM.Tool.t()) :: map()
    @spec validate(any(), keyword() | map() | struct()) ::
            {:error, ReqLLM.Error.t()} | {:ok, any() | keyword() | list() | map()}
  end

  public_api ReqLLM.Schema.EvictionStrategy do
    @callback select_victim([entry(), ...]) :: entry()
    @type entry() :: %{schema: map(), inserted_at: integer(), last_access: integer()}
  end

  public_api ReqLLM.Schema.EvictionStrategy.FIFO do
  end

  public_api ReqLLM.Schema.EvictionStrategy.LRU do
  end
end
