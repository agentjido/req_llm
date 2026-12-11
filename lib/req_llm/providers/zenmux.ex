defmodule ReqLLM.Providers.Zenmux do
  @moduledoc """
  Zenmux provider – OpenAI Chat Completions compatible with Zenmux's unified API.

  ## Implementation

  Uses built-in OpenAI-style encoding/decoding defaults.
  No custom wrapper modules – leverages the standard OpenAI-compatible implementations.

  ## Zenmux-Specific Extensions

  Beyond standard OpenAI parameters, Zenmux supports:
  - `provider` - Provider routing configuration with routing strategy and fallback
  - `model_routing_config` - Model selection and routing within the same provider
  - `reasoning` - Reasoning process configuration (enable, depth, expose)
  - `web_search_options` - Web search tool configuration
  - `verbosity` - Output detail level (low, medium, high)

  ## Provider Routing

  Zenmux supports advanced provider routing with the `provider` option:
  - `routing.type` - Routing type (priority, round_robin, least_latency)
  - `routing.primary_factor` - Primary consideration (cost, speed, quality)
  - `routing.providers` - List of providers for routing
  - `fallback` - Failover strategy (true, false, or specific provider name)

  ## Model Routing

  Configure model selection with `model_routing_config`:
  - `available_models` - List of model names for routing
  - `preference` - Preferred model name
  - `task_info` - Task metadata (task_type, complexity)

  See `provider_schema/0` for the complete Zenmux-specific schema and
  `ReqLLM.Provider.Options` for inherited OpenAI parameters.

  ## Configuration

      # Add to .env file
      ZENMUX_API_KEY=sk-ai-v1-...
  """

  use ReqLLM.Provider,
    id: :zenmux,
    default_base_url: "https://zenmux.ai/api/v1",
    default_env_key: "ZENMUX_API_KEY"

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1, maybe_put: 3]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.OpenAICompatReasoning
  alias ReqLLM.Provider.StructuredOutput

  @provider_schema [
    provider: [
      type: :map,
      doc: "Provider routing configuration with routing strategy and fallback"
    ],
    model_routing_config: [
      type: :map,
      doc: "Model selection and routing configuration within the same provider"
    ],
    reasoning: [
      type: :map,
      doc: "Reasoning process configuration (enable, depth, expose)"
    ],
    web_search_options: [
      type: :map,
      doc: "Web search tool configuration"
    ],
    verbosity: [
      type: {:in, ~w(low medium high)},
      doc: "Output detail level"
    ],
    max_completion_tokens: [
      type: :pos_integer,
      doc: "Maximum number of tokens to generate (includes reasoning tokens)"
    ]
  ]

  @doc """
  Custom prepare_request for :object operations to maintain Zenmux-specific max_tokens handling.

  Ensures that structured output requests have adequate token limits while delegating
  other operations to the default implementation.
  """
  @impl ReqLLM.Provider
  def prepare_request(:object, model_spec, prompt, opts) do
    opts_with_tool = StructuredOutput.inject_tool(opts, model_spec, min_max_tokens: 200)
    Defaults.prepare_request(__MODULE__, :chat, model_spec, prompt, opts_with_tool)
  end

  def prepare_request(:embedding, _model_spec, _input, _opts) do
    supported_operations = [:chat, :object]

    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: :embedding not supported by #{inspect(__MODULE__)}. " <>
           "Supported operations: #{inspect(supported_operations)}"
     )}
  end

  def prepare_request(operation, model_spec, input, opts) do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  @impl ReqLLM.Provider
  def translate_options(_operation, _model, opts) do
    warnings = []

    {max_tokens, opts} = Keyword.pop(opts, :max_tokens)

    opts =
      if max_tokens do
        Keyword.put(opts, :max_completion_tokens, max_tokens)
      else
        opts
      end

    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)

    opts =
      case reasoning_effort do
        :none -> Keyword.put(opts, :reasoning_effort, "none")
        :minimal -> Keyword.put(opts, :reasoning_effort, "minimal")
        :low -> Keyword.put(opts, :reasoning_effort, "low")
        :medium -> Keyword.put(opts, :reasoning_effort, "medium")
        :high -> Keyword.put(opts, :reasoning_effort, "high")
        :xhigh -> Keyword.put(opts, :reasoning_effort, "xhigh")
        :default -> opts
        nil -> opts
        other -> Keyword.put(opts, :reasoning_effort, other)
      end

    opts = Keyword.delete(opts, :reasoning_token_budget)

    {opts, Enum.reverse(warnings)}
  end

  @doc """
  Custom body builder adding Zenmux-specific extensions to the default OpenAI-compatible format.

  Adds support for Zenmux routing and configuration parameters:
  - provider (routing configuration)
  - model_routing_config (model selection)
  - reasoning (reasoning process config)
  - web_search_options (web search config)
  - verbosity (output detail level)
  - reasoning_effort (reasoning level)
  - max_completion_tokens (replaces max_tokens)
  """
  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    body = Defaults.default_build_body(operation, model, input, opts)
    provider_opts = opts[:provider_options] || []
    tool_choice_opt = opts[:tool_choice]

    body =
      if !Map.has_key?(body, :tool_choice) and tool_choice_opt do
        Map.put(body, :tool_choice, tool_choice_opt)
      else
        body
      end

    body
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
    |> maybe_put(
      :max_completion_tokens,
      opts[:max_completion_tokens] || provider_opts[:max_completion_tokens]
    )
    |> maybe_put(:provider, opts[:provider] || provider_opts[:provider])
    |> maybe_put(
      :model_routing_config,
      opts[:model_routing_config] || provider_opts[:model_routing_config]
    )
    |> maybe_put(:reasoning, opts[:reasoning] || provider_opts[:reasoning])
    |> maybe_put(
      :web_search_options,
      opts[:web_search_options] || provider_opts[:web_search_options]
    )
    |> maybe_put(:verbosity, opts[:verbosity] || provider_opts[:verbosity])
    |> maybe_put(:reasoning_effort, opts[:reasoning_effort])
    |> add_stream_options(opts)
  end

  defp add_stream_options(body, request_options) do
    if request_options[:stream] do
      maybe_put(body, :stream_options, %{include_usage: true})
    else
      body
    end
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = req, %HTTPResponse{status: 200} = resp) do
    body = ensure_parsed_body(resp.body)
    reasoning_details = OpenAICompatReasoning.extract_reasoning_details(body)
    body_with_tool_calls = OpenAICompatReasoning.apply_deepseek_tool_calls(body)

    case Defaults.default_decode_response(req, %{resp | body: body_with_tool_calls}) do
      {:ok, decoded} ->
        {:ok, OpenAICompatReasoning.attach_to_response(decoded, reasoning_details)}

      {:error, _reason} = error ->
        error
    end
  end

  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    Defaults.default_decode_response(req, resp)
  end

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :zenmux_reasoning

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, zenmux_reasoning: :zenmux_reasoning)
end
