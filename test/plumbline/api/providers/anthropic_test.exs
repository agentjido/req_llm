defmodule Plumbline.Api.Providers.AnthropicTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Anthropic do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec map_reasoning_effort_to_budget(String.t() | atom()) :: nil | pos_integer()
    @spec tool_to_anthropic_format(ReqLLM.Tool.t() | map()) :: map()
  end

  public_api ReqLLM.Providers.Anthropic.AdapterHelpers do
    @spec enforce_strict_schema_requirements(term()) :: term()
    @spec extract_and_set_object(ReqLLM.Response.t()) :: ReqLLM.Response.t()
    @spec extract_object_from_text(ReqLLM.Response.t(), keyword()) :: ReqLLM.Response.t()
    @spec extract_stub_tools_from_messages(map()) :: [map()]
    @spec maybe_add_output_config(map(), keyword()) :: map()
    @spec maybe_add_output_format(map(), ReqLLM.Provider.operation(), atom(), keyword()) :: map()
    @spec maybe_add_param(map(), atom(), term()) :: map()
    @spec maybe_add_thinking(map(), keyword()) :: map()
    @spec prepare_structured_output_context(ReqLLM.Context.t(), keyword()) ::
            {ReqLLM.Context.t(), keyword()}
    @spec strict_json_schema(%{:schema => term(), optional(atom()) => term()}) :: map()
    @spec strip_constraints_recursive(term()) :: term()
    @spec structured_output_mode(keyword() | map()) :: atom()
  end

  public_api ReqLLM.Providers.Anthropic.Context do
    @spec encode_request(ReqLLM.Context.t(), LLMDB.Model.t() | map()) :: map()
  end

  public_api ReqLLM.Providers.Anthropic.PlatformReasoning do
    @function add_reasoning_to_additional_fields: 2
    @spec add_reasoning_to_additional_fields(
            keyword(),
            nil | pos_integer(),
            LLMDB.Model.t() | nil
          ) ::
            keyword()
    @spec maybe_add_effort_to_additional_fields(keyword(), String.t() | atom(), LLMDB.Model.t()) ::
            keyword()
    @spec maybe_clean_thinking_after_translation(keyword(), ReqLLM.Provider.operation()) ::
            keyword()
    @spec move_fields(keyword()) :: keyword()
    @spec prepare_adaptive_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.Anthropic.Response do
    @spec decode_response(map(), LLMDB.Model.t()) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  end

  public_api ReqLLM.Providers.Anthropic.ResponseBuilder do
  end
end
