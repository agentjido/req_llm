defmodule Plumbline.Api.OutputTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Output do
    @function array: 1
    @function choice: 1
    @function json: 0
    @function object: 1
    @function result: 2
    @spec array(term(), keyword()) :: t()
    @spec choice([String.t()], keyword()) :: t()
    @spec json(keyword()) :: t()
    @spec object(term(), keyword()) :: t()
    @spec result(ReqLLM.Response.t(), t(), keyword()) :: ReqLLM.Output.Result.t()
    @spec text() :: t()
    @struct choices: :optional,
            description: :optional,
            element: :optional,
            name: :optional,
            schema: :optional,
            type: :required
    @type contract() :: %{
            descriptor: t(),
            operation: :chat | :object,
            compiled_schema: map() | nil,
            wrapped?: boolean()
          }
    @type output_type() :: :array | :choice | :json | :object | :text
    @type repair_callback() :: (ReqLLM.Output.Result.t() -> {:error, term()} | {:ok, term()})
    @type runtime_config() :: %{
            enabled?: boolean(),
            policy: validation_policy(),
            repair: nil | repair_callback()
          }
    @type t() :: %ReqLLM.Output{
            choices: [String.t()] | nil,
            description: String.t() | nil,
            element: nil | term(),
            name: String.t() | nil,
            schema: nil | term(),
            type: output_type()
          }
    @type validation_policy() :: :compatible | :strict | :warn
  end

  public_api ReqLLM.Output.Result do
    @struct errors: :required,
            policy: :required,
            provider_metadata: :required,
            raw: :required,
            repairs: :required,
            source: :required,
            valid?: :required,
            value: :required,
            warnings: :required
    @type repair() :: %{
            :type => :callback | :json_repair | :legacy_type_coercion,
            :status => :applied | :failed,
            optional(:reason) => String.t()
          }
    @type source() :: :missing | :response_object | :text | :tool_call
    @type t() :: %ReqLLM.Output.Result{
            errors: [validation_error()],
            policy: ReqLLM.Output.validation_policy(),
            provider_metadata: map(),
            raw: term(),
            repairs: [repair()],
            source: source(),
            valid?: boolean(),
            value: term(),
            warnings: [String.t()]
          }
    @type validation_error() :: %{
            type: :invalid_type | :missing_value | :schema_validation,
            message: String.t()
          }
  end
end
