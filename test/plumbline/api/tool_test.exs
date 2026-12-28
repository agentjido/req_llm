defmodule Plumbline.Api.ToolTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Tool do
    @function to_schema: 1
    @spec execute(t(), term()) :: {:error, term()} | {:ok, term()}
    @spec new!(tool_opts()) :: no_return() | t()
    @spec new(tool_opts()) :: {:error, term()} | {:ok, t()}
    @spec provider_options(t(), String.t() | atom()) :: map()
    @spec schema() :: Zoi.schema()
    @spec to_json_schema(t()) :: map()
    @spec to_schema(t(), atom()) :: map()
    @spec valid_name?(String.t()) :: boolean()
    @spec validate_input(t(), term()) :: {:error, term()} | {:ok, map()}
    @struct callback: :required,
            compiled: :optional,
            description: :required,
            name: :required,
            parameter_schema: :optional,
            provider_options: :optional,
            strict: :optional
    @type callback() :: callback_fun() | callback_mfa()
    @type callback_fun() :: (map() -> {:error, term()} | {:ok, term()})
    @type callback_mfa() :: {module(), atom(), list()} | {module(), atom()}
    @type t() :: %ReqLLM.Tool{
            callback: any(),
            compiled: any() | nil,
            description: binary(),
            name: binary(),
            parameter_schema: any(),
            provider_options: any(),
            strict: boolean()
          }
    @type tool_opts() :: [
            name: String.t(),
            description: String.t(),
            parameter_schema: keyword() | map(),
            validate_json_schema: boolean(),
            callback: callback(),
            strict: boolean(),
            provider_options: keyword() | map()
          ]
  end
end
