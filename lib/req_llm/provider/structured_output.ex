defmodule ReqLLM.Provider.StructuredOutput do
  @moduledoc false

  alias ReqLLM.Provider.Options

  @default_tool_name "structured_output"
  @default_tool_description "Generate structured output matching the provided schema"

  @doc false
  def has_other_tools?(opts) do
    Enum.any?(
      Keyword.get(opts, :tools, []),
      &(ReqLLM.MapAccess.get(&1, :name) != @default_tool_name)
    )
  end

  @doc false
  def require_all_properties(%{"type" => "object", "properties" => properties} = schema) do
    schema
    |> Map.put("required", Map.keys(properties))
    |> Map.put("additionalProperties", false)
  end

  def require_all_properties(schema), do: schema

  @spec build_tool(map(), keyword()) :: ReqLLM.Tool.t()
  def build_tool(compiled_schema, opts \\ []) when is_map(compiled_schema) and is_list(opts) do
    compiled_schema.schema
    |> tool_options(opts)
    |> ReqLLM.Tool.new!()
  end

  @doc false
  def tool_options(schema, opts) do
    [
      name: Keyword.get(opts, :name, @default_tool_name),
      description: Keyword.get(opts, :description, @default_tool_description),
      parameter_schema: schema,
      callback: fn _args -> {:ok, "structured output generated"} end
    ]
    |> maybe_put_strict(Keyword.get(opts, :strict))
  end

  @doc false
  def with_context_tool(context, opts, kind) do
    tool = build_tool(Keyword.fetch!(opts, :compiled_schema))

    choice =
      case kind do
        :function -> function_choice(tool.name)
        :tool -> %{type: "tool", name: tool.name}
      end

    context = Map.put(context, :tools, [tool | Map.get(context, :tools, [])])

    opts =
      opts
      |> Keyword.put(:tools, [tool | Keyword.get(opts, :tools, [])])
      |> Keyword.put(:tool_choice, choice)

    {context, opts}
  end

  @spec tool_choice_for_model(term(), keyword()) :: map() | String.t()
  def tool_choice_for_model(model_spec, opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name, @default_tool_name)
    forced = function_choice(name)

    case resolve_model(model_spec) do
      {:ok, model} ->
        if get_in(model.capabilities, [:tools, :forced_choice]) == false do
          "required"
        else
          forced
        end

      _other ->
        forced
    end
  end

  @doc false
  def put_function_tool(opts, compiled_schema, config) do
    tool = build_tool(compiled_schema, config)
    choice = Keyword.get_lazy(config, :tool_choice, fn -> function_choice(tool.name) end)

    opts
    |> Keyword.update(:tools, [tool], &[tool | &1])
    |> Keyword.put(:tool_choice, choice)
  end

  defp function_choice(name), do: %{type: "function", function: %{name: name}}

  @spec inject_tool(keyword(), term(), keyword()) :: keyword()
  def inject_tool(opts, model_spec, config \\ []) when is_list(opts) and is_list(config) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)

    config =
      case Keyword.get(config, :tool_choice, :forced) do
        :for_model -> Keyword.put(config, :tool_choice, tool_choice_for_model(model_spec, config))
        :forced -> Keyword.delete(config, :tool_choice)
        _ -> config
      end

    opts
    |> put_function_tool(compiled_schema, config)
    |> maybe_put_parallel_tool_calls(Keyword.get(config, :parallel_tool_calls))
    |> maybe_delete_response_format(Keyword.get(config, :delete_response_format, false))
    |> maybe_put_max_tokens_default(model_spec, config)
    |> maybe_enforce_min_max_tokens(Keyword.get(config, :min_max_tokens))
    |> maybe_put_operation(Keyword.get(config, :operation, :object))
  end

  @spec ensure_min_max_tokens(keyword(), pos_integer()) :: keyword()
  def ensure_min_max_tokens(opts, min_tokens)
      when is_list(opts) and is_integer(min_tokens) and min_tokens > 0 do
    case Keyword.get(opts, :max_tokens) do
      tokens when is_integer(tokens) and tokens < min_tokens ->
        Keyword.put(opts, :max_tokens, min_tokens)

      _tokens ->
        opts
    end
  end

  defp resolve_model(%LLMDB.Model{} = model), do: {:ok, model}
  defp resolve_model(model_spec), do: ReqLLM.model(model_spec)

  defp maybe_put_strict(tool_opts, nil), do: tool_opts
  defp maybe_put_strict(tool_opts, strict), do: Keyword.put(tool_opts, :strict, strict)

  defp maybe_put_parallel_tool_calls(opts, nil), do: opts

  defp maybe_put_parallel_tool_calls(opts, value) do
    Keyword.put(opts, :parallel_tool_calls, value)
  end

  defp maybe_delete_response_format(opts, true), do: Keyword.delete(opts, :response_format)
  defp maybe_delete_response_format(opts, false), do: opts

  defp maybe_put_max_tokens_default(opts, model_spec, config) do
    if Keyword.get(config, :max_tokens_default, true) do
      default_opts =
        [fallback: Keyword.get(config, :fallback_max_tokens, 4096)]
        |> maybe_put_default_opt(:provider_module, Keyword.get(config, :provider_module))
        |> maybe_put_default_opt(:operation, max_tokens_operation(config))

      Options.put_model_max_tokens_default(opts, model_spec, default_opts)
    else
      opts
    end
  end

  defp max_tokens_operation(config) do
    if Keyword.has_key?(config, :provider_module) do
      Keyword.get(config, :operation, :object)
    end
  end

  defp maybe_put_default_opt(opts, _key, nil), do: opts
  defp maybe_put_default_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_enforce_min_max_tokens(opts, nil), do: opts

  defp maybe_enforce_min_max_tokens(opts, min_tokens) do
    ensure_min_max_tokens(opts, min_tokens)
  end

  defp maybe_put_operation(opts, nil), do: opts
  defp maybe_put_operation(opts, operation), do: Keyword.put(opts, :operation, operation)
end
