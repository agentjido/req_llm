defmodule ReqLLM.Providers.Anthropic.StructuredOutput do
  @moduledoc false

  import ReqLLM.Providers.Anthropic, only: [prepare_request: 4]

  @doc false
  def prepare_json_schema_request(model_spec, prompt, compiled_schema, opts) do
    json_schema = ReqLLM.Schema.to_json(compiled_schema.schema)

    json_schema =
      json_schema
      |> strip_constraints_recursive()
      |> enforce_strict_schema_requirements()

    output_format = %{type: "json_schema", schema: json_schema}

    opts_with_format =
      opts
      |> Keyword.update(
        :provider_options,
        [output_format: output_format],
        &Keyword.put(&1, :output_format, output_format)
      )
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
      |> Keyword.put(:operation, :object)

    prepare_request(:chat, model_spec, prompt, opts_with_format)
  end

  @doc false
  def validate_object_context(prompt) do
    with {:ok, context} <- ReqLLM.Context.normalize(prompt, []) do
      case last_non_system_message(context) do
        %{role: :assistant} ->
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter:
               "Anthropic generate_object/4 does not support contexts ending with an assistant message. Append a user message requesting the structured output."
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
  @spec prepare_strict_tool_request(LLMDB.Model.t() | String.t(), any(), any(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, any()}
  def prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts) do
    schema =
      compiled_schema.schema
      |> ReqLLM.Schema.to_json()
      |> strip_constraints_recursive()
      |> enforce_strict_schema_requirements()

    case ReqLLM.Tool.new(
           name: "structured_output",
           description: "Generate structured output matching the provided schema",
           parameter_schema: schema,
           strict: true,
           callback: fn _args -> {:ok, "structured output generated"} end
         ) do
      {:ok, structured_output_tool} ->
        opts_with_tool =
          opts
          |> Keyword.update(:tools, [structured_output_tool], &[structured_output_tool | &1])
          |> Keyword.put(:tool_choice, %{type: "tool", name: "structured_output"})
          |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
          |> Keyword.put(:operation, :object)

        prepare_request(:chat, model_spec, prompt, opts_with_tool)

      {:error, _} = error ->
        error
    end
  end

  @doc false
  def extract_and_set_object(response, opts) do
    provider_opts = normalize_provider_opts(opts)
    output_format = get_output_format(provider_opts)

    extracted_object =
      if is_map(output_format) and output_format[:type] == "json_schema" do
        # JSON Schema mode: parse text content
        case response.message do
          %ReqLLM.Message{content: content} ->
            text_content =
              Enum.find(content, fn
                %ReqLLM.Message.ContentPart{type: :text} -> true
                _ -> false
              end)

            case text_content do
              %ReqLLM.Message.ContentPart{text: text} ->
                case ReqLLM.JSON.decode(text, opts) do
                  {:ok, json} -> json
                  _ -> find_structured_output(response, opts)
                end

              _ ->
                find_structured_output(response, opts)
            end

          _ ->
            find_structured_output(response, opts)
        end
      else
        find_structured_output(response, opts)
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

  defp find_structured_output(response, opts) do
    response
    |> ReqLLM.Response.tool_calls()
    |> ReqLLM.ToolCall.find_args("structured_output", opts)
  end

  @doc false
  def determine_output_mode(_model, opts) do
    provider_opts = Keyword.get(opts, :provider_options, [])
    explicit_mode = Keyword.get(provider_opts, :anthropic_structured_output_mode, :auto)

    case explicit_mode do
      :auto ->
        if has_other_tools?(opts) do
          :tool_strict
        else
          :json_schema
        end

      mode ->
        mode
    end
  end

  @doc false
  def has_other_tools?(opts) do
    tools = Keyword.get(opts, :tools, [])
    Enum.any?(tools, fn tool -> tool.name != "structured_output" end)
  end

  defp enforce_strict_schema_requirements(
         %{"type" => "object", "properties" => properties} = schema
       ) do
    all_property_names = Map.keys(properties)

    schema
    |> Map.put("required", all_property_names)
    |> Map.put("additionalProperties", false)
  end

  defp enforce_strict_schema_requirements(schema), do: schema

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
