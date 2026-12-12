defmodule ReqLLM.Providers.Azure.Options do
  @moduledoc false

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [call_formatter: 3, effective_model_id: 1, get_formatter: 2, get_model_family: 1]

  alias ReqLLM.Providers.Anthropic.PlatformReasoning
  alias ReqLLM.Providers.Azure

  require Logger

  @service_tier_families ["gpt", "text-embedding", "o1", "o3", "o4"]

  @logprobs_option_keys [:openai_logprobs, :openai_top_logprobs]
  @unsupported_logprobs_warning "openai_logprobs and openai_top_logprobs apply only to Azure OpenAI Chat Completions. This request uses a different Azure path, so logprobs will be ignored."

  def translate_options(operation, model, opts) do
    model_id = effective_model_id(model)

    case get_model_family(model_id) do
      family
      when family in [
             "gpt",
             "text-embedding",
             "o1",
             "o3",
             "o4",
             "deepseek",
             "mai-ds",
             "grok",
             "mistral"
           ] ->
        synthetic_model = %{model | provider: :openai}
        ReqLLM.Providers.OpenAI.translate_options(operation, synthetic_model, opts)

      "claude" ->
        synthetic_model = %{model | provider: :anthropic}
        ReqLLM.Providers.Anthropic.translate_options(operation, synthetic_model, opts)

      _ ->
        {opts, []}
    end
  end

  def tool_call_id_policy(_operation, model, _opts) do
    model_id = effective_model_id(model)

    case get_model_family(model_id) do
      "claude" ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          enforce_turn_boundary: true
        }

      _ ->
        %{mode: :passthrough}
    end
  end

  def planned_options(:pre_validate_options, operation, plan, opts) do
    pre_validate_options(operation, plan.model, opts, plan.stream_decoder)
  end

  def planned_options(
        :translate_options,
        operation,
        %{wire_protocol: :anthropic_messages} = plan,
        opts
      ) do
    ReqLLM.Providers.Anthropic.translate_options(
      operation,
      %{plan.model | provider: :anthropic},
      opts
    )
  end

  def planned_options(:translate_options, operation, plan, opts) do
    model = %{plan.model | provider: :openai}

    ReqLLM.Providers.OpenAI.planned_options(
      :translate_options,
      operation,
      %{plan | model: model},
      opts
    )
  end

  def pre_validate_options(operation, model, opts) do
    pre_validate_options(operation, model, opts, get_formatter(effective_model_id(model), model))
  end

  defp pre_validate_options(operation, model, opts, formatter) do
    {opts, logprobs_warnings} = unsupported_logprobs(operation, formatter, opts)

    {opts, formatter_warnings} =
      if function_exported?(formatter, :pre_validate_options, 3) do
        call_formatter(formatter, :pre_validate_options, [operation, model, opts])
      else
        {opts, []}
      end

    {opts, logprobs_warnings ++ formatter_warnings}
  end

  defp unsupported_logprobs(operation, formatter, opts) do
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

  @doc false

  def disable_parallel_tool_calls(opts, false), do: opts

  def disable_parallel_tool_calls(opts, true) do
    Keyword.update(
      opts,
      :provider_options,
      [openai_parallel_tool_calls: false],
      &Keyword.put(&1, :openai_parallel_tool_calls, false)
    )
  end

  @doc false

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
  @doc false
  def maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "claude" do
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end

  @doc false

  def maybe_warn_service_tier(opts, model_family, model_id) do
    service_tier =
      get_in(opts, [:provider_options, :service_tier]) ||
        Keyword.get(opts, :service_tier)

    if service_tier && model_family not in @service_tier_families do
      Logger.warning(
        "service_tier is only supported for OpenAI models, ignoring for '#{model_id}'"
      )

      opts
      |> Keyword.update(:provider_options, [], &Keyword.delete(&1, :service_tier))
      |> Keyword.delete(:service_tier)
    else
      opts
    end
  end
end
