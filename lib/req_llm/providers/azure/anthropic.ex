defmodule ReqLLM.Providers.Azure.Anthropic do
  @moduledoc """
  Anthropic model family support for Azure.

  Handles Claude models deployed on Azure's infrastructure.

  This module acts as a thin adapter between Azure's API and Anthropic's native
  message format. It delegates to the native Anthropic modules for all format
  conversion.

  ## Key Differences from Native Anthropic

  - Uses `x-api-key` header (same as native Anthropic, set by parent Azure provider)
  - URL is `/v1/messages` (model specified in body, like native Anthropic)
  - The `anthropic-version` header is set by the parent `Azure` provider via
    `get_anthropic_headers/2`, configurable with `anthropic_version` option

  ## Prompt Caching Support

  Full Anthropic prompt caching is supported. Enable with `anthropic_prompt_cache: true` option.

  ## Extended Thinking Support

  Extended thinking (reasoning) is supported for models that have the capability.
  Enable with `reasoning_effort: :low | :medium | :high` option.

  **Important constraints:**
  - Budget-thinking models use temperature 1.0; adaptive-only models omit sampling parameters
  - If provider option translation changes temperature after reasoning is enabled, thinking will be disabled
  - Models without reasoning capability will log a warning and ignore reasoning params

  ## Structured Output

  Structured output is supported via tool-calling. Use `generate_object/4` with a schema.

  Note: Native Anthropic's `json_schema` structured output mode (beta) is not available on Azure.
  Azure uses the tool-based approach which is stable and well-supported.

  ## Tool Calling

  When no explicit tools are provided but the conversation history contains tool_use
  blocks, stub tool definitions are automatically extracted from the messages to
  satisfy Anthropic's validation requirements.

  ## Streaming

  Streaming is fully supported using the same SSE format as native Anthropic.
  The parent `Azure` provider handles `prepare_request/4` with `stream: true` for building
  streaming requests; this module provides `decode_stream_event/2` for parsing SSE events.
  Usage information is automatically included in streaming responses.
  """

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  require Logger

  @tools [stub_tools: true, tool_choice: :raw, tool_format: :strict]
  @reasoning [unsupported: :drop_and_warn, warn_on_temperature: true]

  @doc """
  Pre-validates and transforms options for Claude models on Azure.
  Handles reasoning_effort/reasoning_token_budget translation to thinking config.
  Warns if json_schema response_format is attempted (not supported on Azure).
  """
  def pre_validate_options(operation, model, opts) do
    {opts, warnings} =
      if ModelHelpers.adaptive_thinking_required?(model) do
        PlatformReasoning.prepare_adaptive_options(operation, model, opts)
      else
        {PlatformReasoning.translate_budget_reasoning(model, opts, @reasoning), []}
      end

    opts = warn_if_json_schema_response_format(opts)
    opts = warn_if_openai_specific_options(opts)
    {opts, warnings}
  end

  defp warn_if_json_schema_response_format(opts) do
    provider_opts = opts[:provider_options] || []
    response_format = opts[:response_format] || provider_opts[:response_format]

    is_json_schema =
      case response_format do
        %{type: "json_schema"} -> true
        %{"type" => "json_schema"} -> true
        _ -> false
      end

    if is_json_schema do
      Logger.warning(
        "response_format with json_schema is not supported for Claude models on Azure. " <>
          "Use generate_object/4 with a schema instead (tool-based structured output)."
      )

      opts
      |> Keyword.delete(:response_format)
      |> Keyword.update(:provider_options, [], &Keyword.delete(&1, :response_format))
    else
      opts
    end
  end

  defp warn_if_openai_specific_options(opts) do
    provider_opts = opts[:provider_options] || []

    if provider_opts[:service_tier] do
      Logger.warning(
        "service_tier is an OpenAI-specific option and is ignored for Claude models on Azure."
      )

      updated_provider_opts = Keyword.delete(provider_opts, :service_tier)
      Keyword.put(opts, :provider_options, updated_provider_opts)
    else
      opts
    end
  end

  @doc """
  Formats a ReqLLM context into Anthropic request format for Azure.

  Delegates to the native Anthropic.Context module and adjusts for Azure's
  deployment-based routing (no model field in body).

  For :object operations, creates a synthetic "structured_output" tool to
  leverage Claude's tool-calling for structured JSON output.
  """
  def format_request(model_id, context, opts) do
    mode = AdapterHelpers.platform_structured_output_mode(opts, false)

    {context, opts} =
      AdapterHelpers.maybe_prepare_structured_output_context(context, opts, mode)

    context =
      ReqLLM.ToolCallIdCompat.apply_context_with_policy(
        context,
        tool_call_id_policy(),
        opts
      )

    context
    |> Anthropic.Context.encode_request(%{model: model_id})
    |> AdapterHelpers.put_sampling_params(opts)
    |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> AdapterHelpers.maybe_add_output_config(opts)
    |> AdapterHelpers.maybe_add_platform_tools(opts, @tools)
    |> Anthropic.maybe_apply_prompt_caching(opts)
  end

  defp tool_call_id_policy do
    %{
      mode: :sanitize,
      invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
      enforce_turn_boundary: true
    }
  end

  @doc """
  Parses Anthropic response from Azure into ReqLLM format.

  Delegates to the native Anthropic.Response module.

  For :object operations, extracts the structured output from the tool call.

  Note: Azure responses don't include a "model" field since the deployment
  determines the model. We use the azure_model.id for response tracking.
  """
  def parse_response(body, %LLMDB.Model{} = azure_model, opts) when is_map(body) do
    model_id =
      if azure_model.id do
        azure_model.id
      else
        Logger.debug(
          "Azure model ID is nil, using fallback 'azure-anthropic' for response tracking"
        )

        "azure-anthropic"
      end

    model_id = ReqLLM.ModelId.normalize(model_id, "azure-anthropic")
    AdapterHelpers.decode_platform_response(body, model_id, opts, false)
  end

  @doc "Returns the initial state for decoding an Anthropic stream on Azure."
  defdelegate init_stream_state(), to: Anthropic.Response

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Delegates to native Anthropic SSE event parsing since Azure uses the same
  streaming format.
  """
  defdelegate decode_stream_event(event, model), to: Anthropic.Response

  @doc """
  Decodes Server-Sent Events for streaming responses with accumulated state.
  """
  defdelegate decode_stream_event(event, model, state), to: Anthropic.Response

  def flush_stream_state(state) do
    model = LLMDB.Model.new!(%{id: "azure-anthropic", provider: :anthropic})
    Anthropic.Response.flush_stream_state(model, state)
  end

  @doc """
  Extracts usage metadata from the response body.

  Delegates to the native Anthropic provider.
  """
  defdelegate extract_usage(body, model), to: Anthropic

  @doc """
  Anthropic Claude models do not support embeddings.

  Note: This function should never be called under normal operation. The parent
  `Azure` provider validates embedding requests and rejects Claude models with
  a proper error tuple before reaching this point. This exists only as a safety
  net for direct formatter calls.
  """
  def format_embedding_request(_model_id, _text, _opts) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "Claude models do not support embeddings. Use an OpenAI embedding model."
     )}
  end

  @doc """
  Cleans up thinking config if incompatible with other options.

  Delegates to shared PlatformReasoning module.
  See `ReqLLM.Providers.Anthropic.PlatformReasoning.maybe_clean_thinking_after_translation/2`.
  """
  defdelegate maybe_clean_thinking_after_translation(opts, operation), to: PlatformReasoning

  @doc false
  @spec resolved_reasoning_contract() :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract, do: :platform_anthropic
end
