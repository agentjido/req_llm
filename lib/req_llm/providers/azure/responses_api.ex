defmodule ReqLLM.Providers.Azure.ResponsesAPI do
  @moduledoc """
  Azure Responses API adapter.

  Thin wrapper around `ReqLLM.Providers.OpenAI.ResponsesAPI` that delegates all
  encoding/decoding to the native OpenAI implementation.

  ## Endpoint

  Azure Responses API uses: `{base_url}/responses?api-version=...`
  where base_url ends with `/openai` (model specified in request body, not in URL path)

  ## Supported Models

  Models with `"api": "responses"` in their metadata:
  - codex-mini, gpt-5-codex, gpt-5.1-codex-mini
  - Future models that use the Responses API format

  ## Reasoning Effort

  Accepts the top-level `:reasoning_effort` option (`:minimal | :low | :medium |
  :high | :xhigh | :none` or the equivalent string) and forwards it to the
  Responses API as `"reasoning": {"effort": <level>}`.

  ## Parallel Tool Calls

  Accepts `parallel_tool_calls` via the top-level option, or via
  `provider_options[:openai_parallel_tool_calls]` (Azure's preferred key) or
  `provider_options[:parallel_tool_calls]`. Forwarded to the Responses API
  as the top-level `"parallel_tool_calls"` boolean. An explicit `false` is
  preserved.
  """

  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @doc """
  Formats a request body for the Azure Responses API.

  Delegates to the native OpenAI Responses API encoder.
  """
  @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
  def format_request(model_id, context, opts) when is_list(opts) do
    provider_opts = opts[:provider_options] || []

    parallel_tool_calls =
      fetch_first([
        {opts, :parallel_tool_calls},
        {provider_opts, :openai_parallel_tool_calls},
        {provider_opts, :parallel_tool_calls}
      ])

    fake_request = %{
      options: %{
        model: model_id,
        id: model_id,
        req_llm_model: request_model(model_id, opts),
        context: context,
        stream: opts[:stream],
        max_tokens: opts[:max_tokens],
        max_output_tokens: opts[:max_output_tokens],
        max_completion_tokens: opts[:max_completion_tokens],
        reasoning_effort: opts[:reasoning_effort],
        parallel_tool_calls: parallel_tool_calls,
        tools: opts[:tools],
        tool_choice: opts[:tool_choice],
        provider_options: provider_opts
      }
    }

    ResponsesAPI.build_body(fake_request)
  end

  @doc """
  Formats a request body for the Azure Responses API compaction endpoint.

  Delegates to `ReqLLM.Providers.OpenAI.ResponsesAPI.build_compact_body/4`.
  """
  @spec format_compact_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
  def format_compact_request(model_id, context, opts) when is_list(opts) do
    fake_request = %{
      options: %{
        model: model_id,
        id: model_id,
        req_llm_model: request_model(model_id, opts),
        operation: :compact,
        context: context,
        provider_options: opts[:provider_options] || []
      }
    }

    ResponsesAPI.build_compact_body(context, model_id, fake_request.options, fake_request)
  end

  defp request_model(model_id, opts) do
    case opts[:req_llm_model] do
      %LLMDB.Model{} = model -> model
      _ -> %LLMDB.Model{provider: :azure, id: model_id}
    end
  end

  defp fetch_first([]), do: nil

  defp fetch_first([{source, key} | rest]) do
    case Keyword.fetch(source, key) do
      {:ok, value} -> value
      :error -> fetch_first(rest)
    end
  end

  @doc """
  Parses a Responses API response body.

  Delegates to the native OpenAI ResponsesAPI decoder.
  """
  @spec parse_response(map(), LLMDB.Model.t(), keyword()) ::
          {:ok, ReqLLM.Response.t() | map()} | {:error, Exception.t()}
  def parse_response(body, model, opts) do
    fake_request = %{
      options: %{
        model: model.id,
        req_llm_model: model,
        operation: opts[:operation],
        context: opts[:context],
        compiled_schema: opts[:compiled_schema]
      }
    }

    fake_response = %{status: 200, body: body}

    case ResponsesAPI.decode_response({fake_request, fake_response}) do
      {_req, %{body: %ReqLLM.Response{} = response}} ->
        {:ok, response}

      {_req, %ReqLLM.Error.API.Response{} = error} ->
        {:error, error}

      {_req, response} when is_map(response) ->
        {:ok, response}
    end
  end

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Delegates to the native OpenAI ResponsesAPI.
  """
  @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def decode_stream_event(event, model) do
    {chunks, _state} = decode_stream_event(event, model, nil)
    chunks
  end

  @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
          {[ReqLLM.StreamChunk.t()], map()}
  def decode_stream_event(event, model, state) do
    ResponsesAPI.decode_stream_event(event, model, state)
  end

  @doc """
  Extracts usage from Azure Responses API payloads.
  """
  @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:ok, map()} | {:error, :no_usage_found}
  def extract_usage(body, _model) do
    parsed_body = ReqLLM.Provider.Utils.ensure_parsed_body(body)

    case parsed_body do
      %{"usage" => usage} ->
        input_tokens = usage["input_tokens"] || 0
        output_tokens = usage["output_tokens"] || 0
        total_tokens = usage["total_tokens"] || input_tokens + output_tokens

        reasoning_tokens =
          usage["reasoning_tokens"] ||
            get_in(usage, ["output_tokens_details", "reasoning_tokens"]) ||
            get_in(usage, ["completion_tokens_details", "reasoning_tokens"]) || 0

        cached_tokens =
          get_in(usage, ["input_tokens_details", "cached_tokens"]) ||
            get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0

        {:ok,
         %{
           input_tokens: input_tokens,
           output_tokens: output_tokens,
           total_tokens: total_tokens,
           cached_tokens: cached_tokens,
           reasoning_tokens: reasoning_tokens
         }}

      _ ->
        {:error, :no_usage_found}
    end
  end

  @doc """
  Azure Responses API models do not support embeddings.
  """
  @spec format_embedding_request(String.t(), term(), keyword()) :: {:error, Exception.t()}
  def format_embedding_request(_model_id, _text, _opts) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "Responses API models do not support embeddings."
     )}
  end
end
