defmodule ReqLLM.Providers.Azure.OpenAI do
  @moduledoc """
  OpenAI model family support for Azure OpenAI Service.

  Handles OpenAI models (GPT-4o, GPT-4, etc.) deployed on Azure.

  This module acts as a thin adapter between Azure's deployment-based API
  and OpenAI's native Chat Completions format, delegating encoding to
  `ReqLLM.Provider.Defaults` and applying Azure-specific modifications.

  ## Key Differences from Standard OpenAI

  - No `model` field in request body (deployment determines the model)
  - Uses same message and tool format as OpenAI Chat API

  ## Reasoning Model Support

  For reasoning models (o1, o3, o4, gpt-4.1, gpt-5), this module automatically:
  - Uses `max_completion_tokens` instead of `max_tokens`
  - Supports `reasoning_effort` option (via provider_options)

  ## Structured Output Support

  Structured output is supported via tools with strict mode. When a tool has
  `strict: true`, this module automatically:
  - Sets `additionalProperties: false` on the parameters schema
  - Makes all properties required

  For structured output generation, use `ReqLLM.generate_object/4` which creates
  a synthetic tool to enforce the output schema. That tool is not strict by default.
  Pass `provider_options: [openai_structured_output_mode: :tool_strict]` to send it with
  `strict: true` and `parallel_tool_calls: false`.

  ## Additional Options

  - `n`: Number of completions to generate (integer, default 1)
  - `parallel_tool_calls`: Whether to allow parallel tool calls (boolean)
  - `service_tier`: Request prioritization ("auto", "default", "priority")
  """

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  require Logger
  require ReqLLM.Debug, as: Debug

  # Model prefixes that use OpenAI-compatible API format
  @openai_compatible_prefixes [
    "gpt",
    "o1",
    "o3",
    "o4",
    "text-embedding",
    "deepseek",
    "mai-ds",
    "grok",
    "Kimi",
    "kimi",
    "mistral"
  ]

  @anthropic_specific_options [
    :anthropic_prompt_cache,
    :anthropic_prompt_cache_ttl,
    :anthropic_version
  ]

  @doc """
  Pre-validates and transforms options for OpenAI models on Azure.
  Warns if Anthropic-specific options are passed.
  """
  @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t() | String.t(), keyword()) ::
          {keyword(), [String.t()]}
  def pre_validate_options(_operation, model, opts) do
    model_id =
      if is_binary(model),
        do: model,
        else: Map.get(model, :provider_model_id) || Map.get(model, :id, "")

    opts
    |> warn_and_remove_anthropic_options()
    |> warn_and_remove_anthropic_thinking_config(model_id)
    |> then(&{&1, []})
  end

  defp warn_and_remove_anthropic_options(opts) do
    case opts[:provider_options] do
      provider_opts when is_list(provider_opts) ->
        found_anthropic_opts =
          @anthropic_specific_options
          |> Enum.filter(&Keyword.has_key?(provider_opts, &1))

        if found_anthropic_opts == [] do
          opts
        else
          Logger.warning(
            "Options #{inspect(found_anthropic_opts)} are Anthropic-specific and are ignored for OpenAI models on Azure."
          )

          updated_provider_opts = Keyword.drop(provider_opts, found_anthropic_opts)

          Keyword.put(opts, :provider_options, updated_provider_opts)
        end

      _ ->
        opts
    end
  end

  defp warn_and_remove_anthropic_thinking_config(opts, model_id) do
    if AdapterHelpers.deepseek_model?(model_id) do
      opts
    else
      case opts[:provider_options] do
        provider_opts when is_list(provider_opts) ->
          amrf = provider_opts[:additional_model_request_fields]

          case amrf do
            %{thinking: _} ->
              warn_and_remove_thinking(opts, provider_opts, amrf)

            %{"thinking" => _} ->
              warn_and_remove_thinking(opts, provider_opts, amrf)

            _ ->
              opts
          end

        _ ->
          opts
      end
    end
  end

  defp warn_and_remove_thinking(opts, provider_opts, amrf) do
    Logger.warning(
      "additional_model_request_fields with thinking config is Anthropic-specific " <>
        "and is ignored for OpenAI models on Azure. " <>
        "For OpenAI reasoning models, use reasoning_effort instead."
    )

    updated_amrf = Map.drop(amrf, [:thinking, "thinking"])

    updated_provider_opts =
      if map_size(updated_amrf) == 0 do
        Keyword.delete(provider_opts, :additional_model_request_fields)
      else
        Keyword.put(provider_opts, :additional_model_request_fields, updated_amrf)
      end

    Keyword.put(opts, :provider_options, updated_provider_opts)
  end

  @doc """
  Formats a ReqLLM context into OpenAI Chat Completions request format.

  Delegates encoding to `ReqLLM.Provider.Defaults.default_build_body/1` then
  applies Azure-specific modifications:
  - Removes `model` field (Azure uses deployment-based routing)
  - Adds token limits appropriate for model type (reasoning vs standard)
  - Adds Azure-specific options (service_tier, reasoning_effort, logprobs)

  Returns a map ready to be JSON-encoded for the Azure OpenAI API.
  """
  @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
  def format_request(model_id, context, opts) do
    warn_if_non_openai_model(model_id)
    provider_opts = opts[:provider_options] || []

    temp_request =
      Req.new(method: :post, url: URI.parse("https://example.com/temp"))
      |> Map.put(:body, {:json, %{}})
      |> Map.put(
        :options,
        Map.new(
          [
            model: model_id,
            context: context,
            operation: opts[:operation] || :chat,
            tools: opts[:tools] || []
          ] ++ Keyword.drop(opts, [:model, :tools, :operation, :provider_options])
        )
      )

    body = Defaults.default_build_body(temp_request)

    final_body =
      body
      |> Map.drop([:model, "model"])
      |> AdapterHelpers.add_token_limits(model_id, opts)
      |> maybe_put(:n, opts[:n])
      |> maybe_put(:reasoning_effort, provider_opts[:reasoning_effort] || opts[:reasoning_effort])
      |> maybe_put(:service_tier, provider_opts[:service_tier])
      |> maybe_put(:logprobs, provider_opts[:openai_logprobs])
      |> maybe_put(:top_logprobs, provider_opts[:openai_top_logprobs])
      |> add_verbosity(provider_opts)
      |> add_stream_options(opts)
      |> add_deepseek_thinking(model_id, provider_opts)
      |> add_parallel_tool_calls(opts, provider_opts)
      |> AdapterHelpers.translate_tool_choice_format()
      |> AdapterHelpers.add_strict_to_tools()
      |> AdapterHelpers.add_response_format(provider_opts)

    Debug.dbug(
      fn -> "Azure OpenAI request body: #{Jason.encode!(final_body, pretty: true)}" end,
      component: :provider
    )

    final_body
  end

  defp warn_if_non_openai_model(model_id) do
    if !Enum.any?(@openai_compatible_prefixes, &String.starts_with?(model_id, &1)) do
      Logger.warning(
        "Model '#{model_id}' does not appear to be OpenAI-compatible. " <>
          "Expected prefix: #{Enum.join(@openai_compatible_prefixes, ", ")}. " <>
          "Proceeding with OpenAI formatting (may fail)."
      )
    end
  end

  # AdapterHelpers.add_parallel_tool_calls/3 chains its sources with `||`, so an explicit
  # `false` falls through to nil and the field is omitted. Azure needs `false` to reach the
  # request body for strict structured output, so this keeps the first present value instead.
  # The shared helper is left unchanged because other providers' request bodies depend on it.
  defp add_parallel_tool_calls(body, opts, provider_opts) do
    value =
      first_present([
        {opts, :parallel_tool_calls},
        {provider_opts, :openai_parallel_tool_calls},
        {provider_opts, :parallel_tool_calls}
      ])

    maybe_put(body, :parallel_tool_calls, value)
  end

  defp first_present([]), do: nil

  defp first_present([{source, key} | rest]) do
    case Keyword.fetch(source, key) do
      {:ok, value} -> value
      :error -> first_present(rest)
    end
  end

  defp add_stream_options(body, opts) do
    if opts[:stream] do
      maybe_put(body, :stream_options, %{include_usage: true})
    else
      body
    end
  end

  defp add_verbosity(body, provider_opts) do
    verbosity = provider_opts[:verbosity]
    maybe_put(body, :verbosity, normalize_verbosity(verbosity))
  end

  defp normalize_verbosity(nil), do: nil
  defp normalize_verbosity(v) when is_atom(v), do: Atom.to_string(v)
  defp normalize_verbosity(v) when is_binary(v), do: v

  defp add_deepseek_thinking(body, model_id, provider_opts) do
    if AdapterHelpers.deepseek_model?(model_id) do
      amrf = provider_opts[:additional_model_request_fields]

      case amrf do
        %{thinking: config} -> maybe_put(body, :thinking, config)
        %{"thinking" => config} -> maybe_put(body, :thinking, config)
        _ -> body
      end
    else
      body
    end
  end

  @doc """
  Formats an embedding request for Azure OpenAI.

  Embedding-specific options (`dimensions`, `encoding_format`) are read from
  `provider_options` where they are placed after schema validation and hoisting.
  """
  @spec format_embedding_request(String.t(), String.t() | [String.t()], keyword()) :: map()
  def format_embedding_request(_model_id, text, opts) do
    provider_opts = opts[:provider_options] || []

    %{input: text}
    |> maybe_put(:user, opts[:user])
    |> maybe_put(:dimensions, provider_opts[:dimensions])
    |> maybe_put(:encoding_format, provider_opts[:encoding_format])
  end

  @doc """
  Parses an Azure OpenAI response into ReqLLM format.

  Uses the centralized OpenAI response decoding from Provider.Defaults.
  """
  @spec parse_response(map(), LLMDB.Model.t(), keyword()) :: {:ok, ReqLLM.Response.t()}
  def parse_response(body, model, opts) do
    context = opts[:context] || %ReqLLM.Context{messages: []}
    operation = opts[:operation]

    {:ok, response} = Defaults.decode_response_body_openai_format(body, model)

    merged_response = ReqLLM.Context.merge_response(context, response)

    final_response =
      if operation == :object do
        extract_and_set_object(merged_response, opts)
      else
        merged_response
      end

    {:ok, final_response}
  end

  defp extract_and_set_object(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  @doc """
  Extracts usage information from Azure OpenAI response.

  Includes all available fields: input_tokens, output_tokens, total_tokens,
  cached_tokens (from prompt_tokens_details), and reasoning_tokens
  (from completion_tokens_details, or inferred from reasoning_content in choices).
  """
  @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:ok, map()} | {:error, :no_usage}
  def extract_usage(body, _model) when is_map(body) do
    case body do
      %{"usage" => usage} ->
        cached = get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0
        completion_tokens = Map.get(usage, "completion_tokens", 0)

        reasoning_from_details =
          get_in(usage, ["completion_tokens_details", "reasoning_tokens"]) || 0

        reasoning =
          if reasoning_from_details > 0 do
            reasoning_from_details
          else
            infer_reasoning_from_choices(body["choices"], completion_tokens)
          end

        {:ok,
         %{
           input_tokens: Map.get(usage, "prompt_tokens", 0),
           output_tokens: completion_tokens,
           total_tokens: Map.get(usage, "total_tokens", 0),
           cached_tokens: cached,
           reasoning_tokens: reasoning
         }}

      _ ->
        {:error, :no_usage}
    end
  end

  def extract_usage(_, _), do: {:error, :no_usage}

  defp infer_reasoning_from_choices(choices, completion_tokens) when is_list(choices) do
    {reasoning_len, answer_len} =
      Enum.reduce(choices, {0, 0}, fn choice, {r_acc, a_acc} ->
        reasoning = get_in(choice, ["message", "reasoning_content"]) || ""
        answer = get_in(choice, ["message", "content"]) || ""
        {r_acc + String.length(reasoning), a_acc + String.length(answer)}
      end)

    total_len = reasoning_len + answer_len

    if reasoning_len > 0 and total_len > 0 do
      round(completion_tokens * reasoning_len / total_len)
    else
      0
    end
  end

  defp infer_reasoning_from_choices(_, _), do: 0

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Uses the same SSE format as standard OpenAI.
  """
  @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def decode_stream_event(event, model) do
    ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)
  end
end
