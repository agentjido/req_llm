defmodule ReqLLM.Providers.Azure.RequestOptions do
  @moduledoc false

  alias ReqLLM.Providers.Anthropic.PlatformReasoning
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.Azure.Endpoints
  alias ReqLLM.Providers.Azure.ModelFamily

  @evaluation_provider_schema Zoi.keyword(
                                [deployment: Zoi.string() |> Zoi.min(1)],
                                unrecognized_keys: :error
                              )

  @spec validate_evaluation_options(keyword()) :: :ok | {:error, Exception.t()}
  def validate_evaluation_options(opts) do
    provider_options = Keyword.get(opts, :provider_options, [])

    case Zoi.parse(@evaluation_provider_schema, provider_options) do
      {:ok, _validated} ->
        :ok

      {:error, _errors} ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "Azure evaluation provider_options only accepts a non-empty deployment string"
         )}
    end
  end

  @spec compact_request_opts(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) :: keyword()
  def compact_request_opts(model, context, opts) do
    model_family = model |> ModelFamily.effective_model_id() |> ModelFamily.get_model_family()

    opts
    |> Keyword.put(:context, context)
    |> Keyword.put(:operation, :compact)
    |> Keyword.put(:base_url, Endpoints.resolve_base_url(model_family, opts))
  end

  @spec process_image_stream_options(LLMDB.Model.t(), String.t(), ReqLLM.Context.t(), keyword()) ::
          keyword()
  def process_image_stream_options(model, model_family, context, opts) do
    ReqLLM.Provider.Options.process_stream!(
      Azure,
      :image,
      model,
      context,
      Keyword.put(opts, :base_url, Endpoints.resolve_base_url(model_family, opts))
    )
  end

  @logprobs_option_keys [:openai_logprobs, :openai_top_logprobs]

  @unsupported_logprobs_warning "openai_logprobs and openai_top_logprobs apply only to Azure OpenAI Chat Completions. This request uses a different Azure path, so logprobs will be ignored."

  @spec unsupported_logprobs(ReqLLM.Provider.operation(), module(), keyword()) ::
          {keyword(), [String.t()]}
  def unsupported_logprobs(operation, formatter, opts) do
    if logprobs_requested?(opts) and not azure_openai_chat_completions?(operation, formatter) do
      {drop_logprobs_options(opts), [@unsupported_logprobs_warning]}
    else
      {opts, []}
    end
  end

  defp azure_openai_chat_completions?(operation, formatter)
       when operation in [:chat, :object] do
    formatter == Azure.OpenAI
  end

  defp azure_openai_chat_completions?(_operation, _formatter), do: false

  defp logprobs_requested?(opts) do
    provider_opts = Keyword.get(opts, :provider_options, [])

    Keyword.get(opts, :openai_logprobs) == true or
      Keyword.get(provider_opts, :openai_logprobs) == true or
      Keyword.has_key?(opts, :openai_top_logprobs) or
      Keyword.has_key?(provider_opts, :openai_top_logprobs)
  end

  defp drop_logprobs_options(opts) do
    opts = Keyword.drop(opts, @logprobs_option_keys)

    case Keyword.get(opts, :provider_options) do
      provider_opts when is_list(provider_opts) ->
        Keyword.put(opts, :provider_options, Keyword.drop(provider_opts, @logprobs_option_keys))

      _ ->
        opts
    end
  end

  @spec disable_parallel_tool_calls(keyword(), boolean()) :: keyword()
  def disable_parallel_tool_calls(opts, false), do: opts

  def disable_parallel_tool_calls(opts, true) do
    Keyword.update(
      opts,
      :provider_options,
      [openai_parallel_tool_calls: false],
      &Keyword.put(&1, :openai_parallel_tool_calls, false)
    )
  end

  # Retrieves an option with provider_options taking precedence over top-level opts.
  # This allows users to specify options either at the top level or nested under provider_options.
  @spec get_provider_option(keyword(), atom(), term()) :: term()
  def get_provider_option(opts, key, default) do
    provider_opts = Keyword.get(opts, :provider_options, [])

    case Keyword.fetch(provider_opts, key) do
      {:ok, value} -> value
      :error -> Keyword.get(opts, key, default)
    end
  end

  @spec validate_image_output_format(keyword()) :: :ok | {:error, Exception.t()}
  def validate_image_output_format(opts) do
    case Keyword.get(opts, :output_format) do
      format when format in [:png, :jpeg] ->
        :ok

      format ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "output_format: #{inspect(format)} is not supported for Azure image models; use :png or :jpeg (:webp is OpenAI only)"
         )}
    end
  end

  # Cleans up thinking options after translation for Claude models.
  # Delegates to PlatformReasoning for consistent cross-platform behavior.
  @spec maybe_clean_thinking_after_translation(keyword(), String.t(), ReqLLM.Provider.operation()) ::
          keyword()
  def maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "claude" do
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end
end
