defmodule ReqLLM.Providers.GoogleVertex.Anthropic do
  @moduledoc """
  Anthropic model family support for Google Vertex AI.

  Handles Claude models (Claude 3.5 Haiku, Claude 3.5 Sonnet, Claude Opus, etc.)
  on Google Vertex AI.

  This module acts as a thin adapter between Vertex AI's GCP infrastructure
  and Anthropic's native message format. It delegates to the native Anthropic
  modules for all format conversion.

  ## Prompt Caching Support

  Full Anthropic prompt caching is supported. Enable with `anthropic_prompt_cache: true` option.

  ## Extended Thinking Support

  Extended thinking (reasoning) is supported for models that support it.
  Enable with `reasoning_effort: "low" | "medium" | "high"` option.
  """

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @tools [stub_tools: false, tool_choice: :raw, tool_format: :any]
  @reasoning [unsupported: :keep, warn_on_temperature: false]

  @doc """
  Pre-validates and transforms options for Claude models on Vertex AI.
  Handles reasoning_effort/reasoning_token_budget translation to thinking config.
  """
  def pre_validate_options(operation, model, opts) do
    if ModelHelpers.adaptive_thinking_required?(model) do
      PlatformReasoning.prepare_adaptive_options(operation, model, opts)
    else
      {PlatformReasoning.translate_budget_reasoning(model, opts, @reasoning), []}
    end
  end

  @doc """
  Formats a ReqLLM context into Anthropic request format for Vertex AI.

  Delegates to the native Anthropic.Context module. Vertex AI uses the
  native Anthropic Messages API format directly.

  For `:object` operations the structured-output strategy depends on
  `anthropic_structured_output_mode` (resolved via `AdapterHelpers.structured_output_mode/1`):

    * `:json_schema` — sends `output_config.format` and leaves the tools alone;
      the model returns the object as message text (grammar-constrained).
    * otherwise (`:auto`) — injects a synthetic `structured_output` tool and
      forces tool choice, relying on Claude's best-effort tool calling.
  """
  def format_request(_model_id, context, opts) do
    mode = AdapterHelpers.platform_structured_output_mode(opts, true)

    {context, opts} =
      AdapterHelpers.maybe_prepare_structured_output_context(context, opts, mode)

    context
    |> Anthropic.Context.encode_request(%{model: opts[:model] || "claude-3-sonnet"})
    |> Map.delete(:model)
    |> Map.put(:anthropic_version, "vertex-2023-10-16")
    |> AdapterHelpers.put_sampling_params(opts)
    |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> AdapterHelpers.maybe_add_output_config(opts)
    |> AdapterHelpers.maybe_add_platform_tools(opts, @tools)
    |> AdapterHelpers.maybe_add_output_format(opts[:operation], mode, opts)
    |> Anthropic.maybe_apply_prompt_caching(opts)
  end

  @doc """
  Parses Anthropic response from Vertex AI into ReqLLM format.

  Delegates to the native Anthropic.Response module.

  For `:object` operations, extracts the structured output: from the message
  text in `:json_schema` mode (`output_config.format`), or from the
  `structured_output` tool call otherwise. The mode is read from `opts`, so the
  caller must forward `anthropic_structured_output_mode` into response decoding
  (see `decode_response/1`).
  """
  def parse_response(body, %LLMDB.Model{} = vertex_model, opts) when is_map(body) do
    model_id =
      ReqLLM.ModelId.normalize(Map.get(body, "model") || vertex_model, "vertex-anthropic")

    AdapterHelpers.decode_platform_response(body, model_id, opts, true)
  end

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Vertex Claude uses Anthropic's native SSE format.
  """
  def decode_stream_event(event, model) do
    Anthropic.Response.decode_stream_event(event, model)
  end

  @doc """
  Initializes streaming state for Claude thinking blocks.
  """
  def init_stream_state do
    Anthropic.Response.init_stream_state()
  end

  @doc """
  Decodes Server-Sent Events with stateful thinking-block assembly.
  """
  def decode_stream_event(event, model, state) do
    Anthropic.Response.decode_stream_event(event, model, state)
  end

  @doc """
  Flushes any buffered streaming thinking blocks.
  """
  def flush_stream_state(model, state) do
    Anthropic.Response.flush_stream_state(model, state)
  end

  @doc """
  Extracts usage metadata from the response body.

  Delegates to the native Anthropic provider.
  """
  def extract_usage(body, model) do
    Anthropic.extract_usage(body, model)
  end

  @doc """
  Cleans up thinking config if incompatible with other options.

  Delegates to shared PlatformReasoning module.
  See `ReqLLM.Providers.Anthropic.PlatformReasoning.maybe_clean_thinking_after_translation/2`.
  """
  def maybe_clean_thinking_after_translation(opts, operation) do
    PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
  end

  @doc false
  @spec resolved_reasoning_contract() :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract, do: :platform_anthropic
end
