defmodule Plumbline.Api.ToolCallIdCompatTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ToolCallIdCompat do
    @function apply_body_with_policy: 2
    @function apply_context_with_policy: 2
    @spec apply_body(module(), atom(), LLMDB.Model.t() | map(), map(), keyword() | map()) :: map()
    @spec apply_body_with_policy(map(), keyword() | policy(), keyword() | map()) :: map()
    @spec apply_context(
            module(),
            atom(),
            LLMDB.Model.t() | map(),
            ReqLLM.Context.t(),
            keyword() | map()
          ) :: ReqLLM.Context.t()
    @spec apply_context_with_policy(ReqLLM.Context.t(), keyword() | policy(), keyword() | map()) ::
            ReqLLM.Context.t()
    @type mode() :: :drop | :passthrough | :sanitize | :strict
    @type policy() :: %{
            optional(:mode) => mode(),
            optional(:invalid_chars_regex) => Regex.t(),
            optional(:max_length) => pos_integer(),
            optional(:enforce_turn_boundary) => boolean(),
            optional(:drop_function_call_ids) => boolean()
          }
  end
end
