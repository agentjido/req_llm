defmodule ReqLLM.RequestPlan.Diagnostic do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input

  @omitted_option_keys [
    :access_token,
    :api_key,
    :auth_file,
    :auth_mode,
    :chatgpt_account_id,
    :compiled_schema,
    :context,
    :fixture,
    :http_options,
    :req_http_options,
    :oauth_file,
    :oauth_http_options,
    :on_finch_request,
    :text
  ]

  @sensitive_option_names ~w(authorization cookie credential header headers password secret token)

  @spec build(ReqLLM.model_input(), atom(), keyword()) ::
          {:ok, ReqLLM.plan_diagnostic()} | {:error, term()}
  def build(model_input, operation, opts \\ [])

  def build(model_input, operation, opts) when is_list(opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_operation(operation),
         {merged_opts, input_warnings} <-
           ReqLLM.Model.Input.merge_tuple_defaults_with_warnings(model_input, operation, opts),
         {:ok, %LLMDB.Model{} = model} <- ReqLLM.model(model_input),
         {:ok, provider_module} <- ReqLLM.provider(model.provider),
         {:ok, plan} <-
           RequestPlan.from_input(
             %Input{operation: operation, model: model, input: nil, options: merged_opts},
             provider_module,
             :declared,
             input_warnings: input_warnings
           ),
         {:ok, normalized_options} <- normalize_options(plan.options),
         {:ok, canonical_options} <- flatten_provider_options(normalized_options),
         {:ok, translated_options, enforceable_warnings, diagnostic_warnings} <-
           translate_options(plan, canonical_options),
         redacted_warnings <-
           redact_warning_values(plan.warnings ++ diagnostic_warnings, canonical_options),
         :ok <- enforce_warning_policy(plan.options, enforceable_warnings, canonical_options) do
      {:ok, diagnostic(plan, canonical_options, translated_options, redacted_warnings)}
    else
      {:error, error} -> {:error, sanitize_error(error)}
    end
  end

  def build(_model_input, _operation, _opts),
    do: invalid_parameter("options must be a keyword list")

  defp diagnostic(plan, canonical_options, translated_options, warnings) do
    %{
      model: %{provider: plan.provider, id: plan.model.id},
      operation: plan.operation,
      surface: plan.surface,
      transport: plan.transport,
      route: route(plan),
      options: %{
        canonical: option_keys(canonical_options),
        translated: option_keys(translated_options)
      },
      fallbacks: [],
      warnings: warnings
    }
  end

  defp validate_options(opts) do
    if Keyword.keyword?(opts), do: :ok, else: invalid_parameter("options must be a keyword list")
  end

  defp validate_operation(operation) when operation in [:chat, :object], do: :ok

  defp validate_operation(operation) do
    invalid_parameter(
      "request planning supports only :chat and :object operations, got: #{inspect(operation)}"
    )
  end

  defp flatten_provider_options(opts) do
    {provider_options, canonical_options} = Keyword.pop(opts, :provider_options, [])

    if Keyword.keyword?(provider_options) do
      {:ok, Keyword.merge(canonical_options, provider_options)}
    else
      invalid_parameter(":provider_options must be a keyword list")
    end
  end

  defp normalize_options(opts) do
    {:ok, ReqLLM.Provider.Reasoning.normalize_options(opts)}
  rescue
    _error -> translation_error()
  end

  defp translate_options(plan, opts) do
    {translated, enforceable, warnings} = ReqLLM.Provider.Options.inspect_translation(plan, opts)
    {:ok, translated, enforceable, warnings}
  rescue
    _error -> translation_error()
  end

  defp enforce_warning_policy(opts, warnings, canonical_options) do
    if warnings != [] and Keyword.get(opts, :on_unsupported, :warn) == :error do
      reason = warnings |> redact_warning_values(canonical_options) |> Enum.join("; ")

      {:error,
       ReqLLM.Error.Validation.Error.exception(
         tag: :unsupported_options,
         reason: reason,
         context: []
       )}
    else
      :ok
    end
  end

  defp route(%RequestPlan{surface: surface, api_module: api_module, transport: transport})
       when surface in [:openai_responses, :openai_chat_completions] do
    %{method: route_method(transport), path: api_module.path()}
  end

  defp route(%RequestPlan{surface: :anthropic_messages, transport: transport}) do
    %{method: route_method(transport), path: "/v1/messages"}
  end

  defp route_method(:websocket), do: :websocket
  defp route_method(_transport), do: :post

  defp option_keys(opts) do
    opts
    |> Keyword.keys()
    |> Enum.reject(&omitted_option_key?/1)
    |> Enum.uniq()
    |> Enum.sort_by(&to_string/1)
  end

  defp omitted_option_key?(key) when key in @omitted_option_keys, do: true

  defp omitted_option_key?(key) when is_atom(key) do
    name = Atom.to_string(key)

    name in @sensitive_option_names or
      String.ends_with?(name, ["_key", "_token", "_secret", "_password", "_header", "_headers"]) or
      String.contains?(name, "credential") or
      String.starts_with?(name, "auth_") or
      String.ends_with?(name, "_auth")
  end

  defp omitted_option_key?(_key), do: true

  defp redact_warning_values(warnings, options) do
    values = collect_binary_values(options)

    Enum.map(warnings, fn warning ->
      Enum.reduce(values, warning, &String.replace(&2, &1, "[REDACTED]"))
    end)
  end

  defp collect_binary_values(value) when is_binary(value),
    do: if(value == "", do: [], else: [value])

  defp collect_binary_values(value) when is_list(value) do
    Enum.flat_map(value, fn
      {_key, item} -> collect_binary_values(item)
      item -> collect_binary_values(item)
    end)
  end

  defp collect_binary_values(%_{} = struct),
    do: struct |> Map.from_struct() |> collect_binary_values()

  defp collect_binary_values(value) when is_map(value) do
    Enum.flat_map(value, fn {_key, item} -> collect_binary_values(item) end)
  end

  defp collect_binary_values(_value), do: []

  @parameter_messages [
    {"options must be a keyword list", :match},
    {"supports only :chat and :object",
     "request planning supports only :chat and :object operations"},
    {"wire protocol", "wire protocol is invalid for the resolved provider"},
    {":stream must be a boolean", :match},
    {"unsupported OpenAI stream transport", :match},
    {"unsupported internal stream transport", :match},
    {"WebSocket transport is not supported", :original},
    {"provider_options namespace", :original},
    {"provider option", "provider option is invalid; verify option names and types"},
    {"pass only one of :req_http_options and :http_options", :match},
    {":http_options must be a keyword list or map with atom keys", :match},
    {":plug cannot intercept Finch requests. Use :http_options with an :adapter", :match},
    {":adapter requires a function of arity 1 or 3, or a {module, argument} pair", :match},
    {"invalid :retry policy in :http_options", :match},
    {"unsupported :http_options key", :original}
  ]

  defp sanitize_error(%Parameter{parameter: parameter}) when is_binary(parameter) do
    safe =
      case Enum.find(@parameter_messages, fn {text, _} -> String.contains?(parameter, text) end) do
        {text, :match} -> text
        {_, :original} -> parameter
        {_, message} -> message
        nil -> "request plan is invalid; verify provider, operation, and transport metadata"
      end

    Parameter.exception(parameter: safe)
  end

  defp sanitize_error(%ReqLLM.Error.Invalid.Provider{provider: provider}) do
    ReqLLM.Error.Invalid.Provider.exception(provider: provider)
  end

  defp sanitize_error(%ReqLLM.Error.Validation.Error{tag: :unsupported_options} = error),
    do: error

  defp sanitize_error(_error) do
    ReqLLM.Error.Validation.Error.exception(
      tag: :invalid_request_plan,
      reason: "Invalid model specification for request planning",
      context: []
    )
  end

  defp translation_error do
    invalid_parameter(
      "provider option translation could not be inspected; verify option names and types"
    )
  end

  defp invalid_parameter(message), do: {:error, Parameter.exception(parameter: message)}
end
