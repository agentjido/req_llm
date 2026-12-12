defmodule ReqLLM.Providers.Anthropic.StructuredOutput do
  @moduledoc false

  alias ReqLLM.Provider.ObjectExtraction

  @doc false
  def object_options(model, compiled_schema, opts) do
    mode = determine_output_mode(model, opts)

    schema =
      compiled_schema.schema
      |> ReqLLM.Schema.to_json()
      |> strip_constraints_recursive()
      |> ReqLLM.Provider.StructuredOutput.require_all_properties()

    with {:ok, output_opts} <- output_options(mode, schema, opts) do
      options =
        output_opts
        |> ReqLLM.Provider.Options.put_model_max_tokens_default(model, fallback: 4096)
        |> Keyword.put(:operation, :object)

      {:ok, options}
    end
  end

  defp output_options(:json_schema, json_schema, opts) do
    output_format = %{type: "json_schema", schema: json_schema}

    {:ok,
     Keyword.update(opts, :provider_options, [output_format: output_format], fn provider_opts ->
       Keyword.put(provider_opts, :output_format, output_format)
     end)}
  end

  defp output_options(:tool_strict, schema, opts) do
    tool_opts = ReqLLM.Provider.StructuredOutput.tool_options(schema, strict: true)

    with {:ok, tool} <- ReqLLM.Tool.new(tool_opts) do
      {:ok,
       opts
       |> Keyword.update(:tools, [tool], &[tool | &1])
       |> Keyword.put(:tool_choice, %{type: "tool", name: tool.name})}
    end
  end

  @doc false
  @spec validate_object_context(term()) :: :ok | {:error, Exception.t()}
  def validate_object_context(prompt) do
    with {:ok, context} <- ReqLLM.Context.normalize(prompt, []) do
      case last_non_system_message(context) do
        %{role: :assistant} ->
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter:
               "Anthropic generate_object/4 does not support contexts ending with an " <>
                 "assistant message. Append a user message requesting the structured output."
           )}

        _message ->
          :ok
      end
    end
  end

  defp last_non_system_message(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    messages
    |> Enum.reject(&(&1.role == :system))
    |> List.last()
  end

  @doc false
  def extract_and_set_object(response, opts) do
    provider_opts = normalize_provider_opts(opts)
    output_format = get_output_format(provider_opts)

    extracted_object =
      if is_map(output_format) and output_format[:type] == "json_schema" do
        ObjectExtraction.tool_call_object(response, opts, text: :first_text_part)
      else
        ObjectExtraction.tool_call_object(response, opts)
      end

    %{response | object: extracted_object}
  end

  defp normalize_provider_opts(opts) when is_list(opts) do
    Keyword.get(opts, :provider_options, [])
  end

  defp normalize_provider_opts(opts) when is_map(opts) do
    provider_opts = Map.get(opts, :provider_options, [])

    cond do
      Keyword.keyword?(provider_opts) -> provider_opts
      is_map(provider_opts) -> Map.to_list(provider_opts)
      true -> provider_opts
    end
  end

  defp get_output_format(provider_opts) when is_list(provider_opts) do
    Keyword.get(provider_opts, :output_format)
  end

  defp get_output_format(provider_opts) when is_map(provider_opts) do
    provider_opts[:output_format]
  end

  @doc false
  def determine_output_mode(_model, opts) do
    case ReqLLM.Providers.Anthropic.AdapterHelpers.structured_output_mode(opts) do
      mode when mode in [:json_schema, :tool_strict] ->
        mode

      _ ->
        if opts[:compiled_schema][:allow_tool_calls] || not has_other_tools?(opts) do
          :json_schema
        else
          :tool_strict
        end
    end
  end

  @doc false
  def has_other_tools?(opts) do
    tools = Keyword.get(opts, :tools, [])
    Enum.any?(tools, fn tool -> tool.name != "structured_output" end)
  end

  defp strip_constraints_recursive(schema) when is_map(schema) do
    schema
    |> Map.drop(["minimum", "maximum", "minLength", "maxLength", "minItems", "maxItems"])
    |> Map.new(fn
      {"properties", props} when is_map(props) ->
        {"properties", Map.new(props, fn {k, v} -> {k, strip_constraints_recursive(v)} end)}

      {"items", items} when is_map(items) ->
        {"items", strip_constraints_recursive(items)}

      {k, v} when is_map(v) ->
        {k, strip_constraints_recursive(v)}

      {k, v} ->
        {k, v}
    end)
  end

  defp strip_constraints_recursive(value), do: value
end
