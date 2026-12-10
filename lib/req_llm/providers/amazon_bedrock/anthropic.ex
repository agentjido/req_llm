defmodule ReqLLM.Providers.AmazonBedrock.Anthropic do
  @moduledoc """
  Anthropic model family support for AWS Bedrock.

  Handles Claude models (Claude 3 Sonnet, Haiku, Opus, etc.) on AWS Bedrock.

  This module acts as a thin adapter between Bedrock's AWS-specific wrapping
  and Anthropic's native message format. It delegates to the native Anthropic
  modules for all format conversion.

  ## Prompt Caching Support

  Enable with `prompt_cache: true`. The Bedrock caching options are bridged to
  Anthropic `cache_control` on both the native InvokeModel API and the
  bedrock-mantle Messages API. With tools present the request routes through the
  Converse API by default.
  """

  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.PromptCache
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers

  @tools [stub_tools: true, tool_choice: :normalize, tool_format: :strict, tool_search: true]

  @doc """
  Returns whether this model family supports toolChoice in Bedrock Converse API.
  """
  def supports_converse_tool_choice?, do: true

  @doc """
  Preserve inference profile prefix for all Anthropic models.

  All Anthropic inference profile models require the region prefix to be preserved
  in the API request path.
  """
  def preserve_inference_profile?(_model_id), do: true

  @doc """
  Formats a ReqLLM context into Anthropic request format for Bedrock.

  Delegates to the native Anthropic.Context module and adds Bedrock-specific
  version parameter.

  For :object operations, creates a synthetic "structured_output" tool to
  leverage Claude's tool-calling for structured JSON output, or sends
  `output_config.format` with `anthropic_structured_output_mode: :json_schema`.
  """
  def format_request(model_id, context, opts) do
    body = messages_body(context, opts)

    if ReqLLM.Providers.AmazonBedrock.compatible_api?(opts) do
      body
      |> Map.put(:model, model_id)
      |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    else
      body
      |> Map.put(:anthropic_version, "bedrock-2023-05-31")
      |> maybe_add_anthropic_beta(opts)
    end
  end

  @doc """
  Anthropic headers for the bedrock-mantle Messages API.
  """
  def mantle_headers(opts) do
    version = {"anthropic-version", "2023-06-01"}

    case anthropic_betas(opts) do
      [] -> [version]
      betas -> [version, {"anthropic-beta", Enum.join(betas, ",")}]
    end
  end

  defp messages_body(context, opts) do
    mode = AdapterHelpers.platform_structured_output_mode(opts, true)

    {context, opts} =
      AdapterHelpers.maybe_prepare_structured_output_context(context, opts, mode)

    context
    |> Anthropic.Context.encode_request(%{model: opts[:model] || "claude-3-sonnet"})
    |> Map.delete(:model)
    |> AdapterHelpers.put_sampling_params(opts)
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> maybe_add_output_effort(opts)
    |> AdapterHelpers.maybe_add_output_format(opts[:operation], mode, opts)
    |> AdapterHelpers.maybe_add_platform_tools(opts, @tools)
    |> Anthropic.maybe_apply_prompt_caching(PromptCache.to_anthropic_opts(opts))
  end

  defp maybe_add_output_effort(body, opts) do
    case get_in(opts, [:provider_options, :additional_model_request_fields, :output_config]) do
      %{effort: effort} when is_binary(effort) ->
        Map.update(body, :output_config, %{effort: effort}, &Map.put(&1, :effort, effort))

      _ ->
        body
    end
  end

  defp maybe_add_anthropic_beta(body, opts) do
    case anthropic_betas(opts) do
      [] -> body
      betas -> Map.put(body, :anthropic_beta, betas)
    end
  end

  defp anthropic_betas(opts) do
    case get_in(opts, [:provider_options, :anthropic_beta]) do
      betas when is_list(betas) -> betas
      _none -> []
    end
  end

  @doc """
  Parses Anthropic response from Bedrock into ReqLLM format.

  Delegates to the native Anthropic.Response module.

  For :object operations, extracts the structured output from the tool call, or
  from the message text in `:json_schema` mode.
  """
  def parse_response(body, opts) when is_map(body) do
    model_id =
      ReqLLM.ModelId.normalize(Map.get(body, "model") || opts[:model], "bedrock-anthropic")

    AdapterHelpers.decode_platform_response(body, model_id, opts, true)
  end

  @doc """
  Parses a streaming chunk for Anthropic models.

  Unwraps the Bedrock-specific encoding then delegates to native Anthropic
  SSE event parsing.
  """
  def parse_stream_chunk(chunk, opts) when is_map(chunk) do
    # First, unwrap the Bedrock AWS event stream encoding
    with {:ok, event} <- AmazonBedrock.Response.unwrap_stream_chunk(chunk) do
      # Create a model struct for Anthropic.Response.decode_stream_event
      model_id = ReqLLM.ModelId.normalize(opts[:model], "bedrock-anthropic")
      model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

      # Delegate to native Anthropic SSE event parsing
      # decode_stream_event expects %{data: event_data} format
      chunks = Anthropic.Response.decode_stream_event(%{data: event}, model)

      # Return first chunk if any, or nil
      case chunks do
        [chunk | _] -> {:ok, chunk}
        [] -> {:ok, nil}
      end
    end
  rescue
    e -> {:error, "Failed to parse stream chunk: #{inspect(e)}"}
  end

  @doc """
  Extracts usage metadata from the response body.

  Delegates to the native Anthropic provider.

  Note: AWS Bedrock does not return a separate `reasoning_tokens` field in its
  response structure. Extended thinking tokens are included in `output_tokens`
  and billed accordingly, but Bedrock's API response only provides `input_tokens`
  and `output_tokens`. This differs from Anthropic's direct API which returns
  `reasoning_tokens` as a separate field.
  """
  def extract_usage(body, model) do
    # Delegate to native Anthropic extract_usage
    Anthropic.extract_usage(body, model)
  end

  @doc false
  @spec resolved_reasoning_contract() :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract, do: :platform_anthropic
end
