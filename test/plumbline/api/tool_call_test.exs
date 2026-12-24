defmodule Plumbline.Api.ToolCallTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ToolCall do
    @function args_map: 1
    @function execute: 2
    @function find_args: 2
    @function from_map: 1
    @function resolve: 2
    @function to_map: 1
    @spec args_json(t()) :: String.t()
    @spec args_map(t(), keyword()) :: map() | nil
    @spec async?(map() | t()) :: boolean()
    @spec builtin?(map() | t()) :: boolean()
    @spec builtin_flag?(any()) :: boolean()
    @spec execute(t(), [ReqLLM.Tool.t()], keyword()) ::
            {:error, resolution() | term()} | {:ok, term()}
    @spec find_args([t()], String.t(), keyword()) :: map() | nil
    @spec flagged_builtin?(any()) :: boolean()
    @spec from_map(map() | t(), keyword()) :: %{
            id: String.t(),
            name: String.t(),
            arguments: map()
          }
    @spec matches_name?(t(), String.t()) :: boolean()
    @spec metadata(term()) :: map()
    @spec name(t()) :: String.t()
    @spec new(String.t() | nil, String.t(), String.t()) :: t()
    @spec new_builtin(String.t() | nil, String.t(), String.t()) :: t()
    @spec provider_native?(map() | t()) :: boolean()
    @spec put_builtin_flag(map(), boolean()) :: map()
    @spec put_metadata(t(), map()) :: t()
    @spec resolve(t(), [ReqLLM.Tool.t()], keyword()) :: resolution()
    @spec schema() :: Zoi.schema()
    @spec to_map(t(), keyword()) :: %{id: String.t(), name: String.t(), arguments: map()}
    @struct function: :required, id: :required, type: :optional
    @type resolution() :: %{
            state: resolution_state(),
            call: t(),
            id: String.t(),
            name: String.t(),
            tool: ReqLLM.Tool.t() | nil,
            raw_arguments: String.t(),
            arguments: map() | nil,
            validated_arguments: map() | nil,
            metadata: map(),
            error: nil | term()
          }
    @type resolution_state() ::
            :invalid | :provider_executed | :provider_native | :unknown | :valid
    @type t() :: %ReqLLM.ToolCall{function: map(), id: binary(), type: binary()}
  end
end
