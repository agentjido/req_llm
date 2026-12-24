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

  @doc """
  Returns whether this model family supports toolChoice in Bedrock Converse API.
  """
  @spec supports_converse_tool_choice?() :: true
  def supports_converse_tool_choice?, do: true

  @doc """
  Preserve inference profile prefix for all Anthropic models.

  All Anthropic inference profile models require the region prefix to be preserved
  in the API request path.
  """
  @spec preserve_inference_profile?(String.t()) :: true
  def preserve_inference_profile?(_model_id), do: true

  @doc """
  Formats a ReqLLM context into Anthropic request format for Bedrock.

  Delegates to the native Anthropic.Context module and adds Bedrock-specific
  version parameter.

  For :object operations, creates a synthetic "structured_output" tool to
  leverage Claude's tool-calling for structured JSON output, or sends
  `output_config.format` with `anthropic_structured_output_mode: :json_schema`.
  """
  @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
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
  @spec mantle_headers(keyword()) :: [{String.t(), String.t()}]
  def mantle_headers(opts) do
    version = {"anthropic-version", "2023-06-01"}

    case anthropic_betas(opts) do
      [] -> [version]
      betas -> [version, {"anthropic-beta", Enum.join(betas, ",")}]
    end
  end

  defp messages_body(context, opts) do
    operation = opts[:operation]
    mode = AdapterHelpers.structured_output_mode(opts)

    # For :object operation, we need to inject the structured_output tool
    {context, opts} =
      if operation == :object and mode != :json_schema do
        AdapterHelpers.prepare_structured_output_context(context, opts)
      else
        {context, opts}
      end

    # Create a fake model struct for Anthropic.Context.encode_request
    model = %{model: opts[:model] || "claude-3-sonnet"}

    # Use 4096 for :object operations (need more tokens for structured output), 1024 otherwise
    default_max_tokens = if operation == :object, do: 4096, else: 1024

    context
    |> Anthropic.Context.encode_request(model)
    |> Map.delete(:model)
    |> AdapterHelpers.maybe_add_param(:max_tokens, opts[:max_tokens] || default_max_tokens)
    |> AdapterHelpers.maybe_add_param(:temperature, opts[:temperature])
    |> AdapterHelpers.maybe_add_param(:top_p, opts[:top_p])
    |> AdapterHelpers.maybe_add_param(:top_k, opts[:top_k])
    |> AdapterHelpers.maybe_add_param(:stop_sequences, opts[:stop_sequences])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> maybe_add_output_effort(opts)
    |> AdapterHelpers.maybe_add_output_format(operation, mode, opts)
    |> maybe_add_tools(opts)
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

  # Add tools from opts to request body (same as native Anthropic provider)
  # Bedrock-specific: If no tools in opts but messages contain tool_use/tool_result,
  # create stub tool definitions to satisfy Bedrock's validation
  defp maybe_add_tools(body, opts) do
    tools = Keyword.get(opts, :tools, [])

    tools =
      case tools do
        [] ->
          AdapterHelpers.extract_stub_tools_from_messages(body)

        tools when is_list(tools) ->
          tools
      end

    case tools do
      [] ->
        body

      tools when is_list(tools) ->
        anthropic_tools = Enum.map(tools, &tool_to_anthropic_format/1)
        body = Map.put(body, :tools, search_tools(opts) ++ anthropic_tools)

        case Keyword.get(opts, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, Anthropic.normalize_tool_choice(choice))
        end
    end
  end

  # The server-side tool search tool leads the list, as on the native provider,
  # when `provider_options: [tool_search: %{}]` is set.
  defp search_tools(opts) do
    case get_in(opts, [:provider_options, :tool_search]) do
      config when is_map(config) -> [Anthropic.build_tool_search_tool(config)]
      _none -> []
    end
  end

  # Convert ReqLLM.Tool or stub map to Anthropic tool format
  defp tool_to_anthropic_format(%ReqLLM.Tool{} = tool) do
    # Use the public helper from native Anthropic provider
    Anthropic.tool_to_anthropic_format(tool)
  end

  # Stub tools are already in Anthropic format
  defp tool_to_anthropic_format(%{name: _, description: _, input_schema: _} = stub), do: stub

  @doc """
  Parses Anthropic response from Bedrock into ReqLLM format.

  Delegates to the native Anthropic.Response module.

  For :object operations, extracts the structured output from the tool call, or
  from the message text in `:json_schema` mode.
  """
  @spec parse_response(map(), keyword() | map()) :: {:ok, ReqLLM.Response.t()}
  def parse_response(body, opts) when is_map(body) do
    # Create a model struct for Anthropic.Response.decode_response
    model_id =
      ReqLLM.ModelId.normalize(Map.get(body, "model") || opts[:model], "bedrock-anthropic")

    model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

    {:ok, response} = Anthropic.Response.decode_response(body, model)
    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      cond do
        opts[:operation] == :object and
            AdapterHelpers.structured_output_mode(opts) == :json_schema ->
          AdapterHelpers.extract_object_from_text(merged_response, opts)

        opts[:operation] == :object ->
          AdapterHelpers.extract_and_set_object(merged_response)

        true ->
          merged_response
      end

    {:ok, final_response}
  end

  @doc """
  Parses a streaming chunk for Anthropic models.

  Unwraps the Bedrock-specific encoding then delegates to native Anthropic
  SSE event parsing.
  """
  @spec parse_stream_chunk(map(), keyword() | map()) ::
          {:ok, ReqLLM.StreamChunk.t() | nil} | {:error, term()}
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
  @spec extract_usage(term(), LLMDB.Model.t()) :: {:ok, map()} | {:error, atom()}
  def extract_usage(body, model) do
    # Delegate to native Anthropic extract_usage
    Anthropic.extract_usage(body, model)
  end
end
