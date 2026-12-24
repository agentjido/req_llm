defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.ToolEncoder do
  @moduledoc false

  @builtin_tool_types ~w(web_search web_search_preview file_search mcp x_search code_interpreter image_generation tool_search clock)

  @spec encode_tool_calls_as_function_calls([ReqLLM.ToolCall.t()]) :: [map()]
  def encode_tool_calls_as_function_calls(tool_calls) do
    tool_calls
    |> Enum.reject(&ReqLLM.ToolCall.builtin?/1)
    |> Enum.map(fn tc ->
      %{
        "type" => "function_call",
        "call_id" => tc.id,
        "name" => ReqLLM.ToolCall.name(tc),
        "arguments" => ReqLLM.ToolCall.args_json(tc)
      }
      |> ReqLLM.Providers.OpenAI.Astra.put_async(ReqLLM.ToolCall.metadata(tc))
      |> put_namespace(ReqLLM.ToolCall.metadata(tc))
    end)
  end

  # A call to a function that tool search loaded carries the namespace it was
  # loaded under: the namespace's name, or the function's own name when it has
  # none. Once the search items are replayed, the API rejects the call unless
  # the namespace comes back with it.
  defp namespace_metadata(item) do
    case item["namespace"] || item[:namespace] do
      namespace when is_binary(namespace) and namespace != "" -> %{namespace: namespace}
      _ -> %{}
    end
  end

  defp put_namespace(item, metadata) do
    case Map.get(metadata, :namespace) || Map.get(metadata, "namespace") do
      namespace when is_binary(namespace) and namespace != "" ->
        Map.put(item, "namespace", namespace)

      _ ->
        item
    end
  end

  @spec function_call_item_metadata(map()) :: map()
  def function_call_item_metadata(item) do
    item
    |> ReqLLM.Providers.OpenAI.Astra.async_metadata()
    |> Map.merge(namespace_metadata(item))
  end

  @spec encode_tools_if_any(Req.Request.t() | %{options: map()}) :: [map()] | nil
  def encode_tools_if_any(request) do
    case request.options[:tools] do
      nil -> nil
      [] -> nil
      tools -> encode_tools_for_responses_api(tools)
    end
  end

  # Functions that share an OpenAI `namespace` provider option are sent as one
  # `namespace` tool, in the position of the first of them. Every other tool
  # keeps its place, so the tool list is identical on every request.
  defp encode_tools_for_responses_api(tools) do
    {entries, namespaces} =
      Enum.reduce(tools, {[], %{}}, fn tool, {entries, namespaces} ->
        encoded = encode_tool_for_responses_api(tool)

        case tool_namespace(tool) do
          nil ->
            {[{:tool, encoded} | entries], namespaces}

          {name, description} ->
            case Map.fetch(namespaces, name) do
              {:ok, {group_description, group_tools}} ->
                {entries,
                 Map.put(
                   namespaces,
                   name,
                   {group_description || description, [encoded | group_tools]}
                 )}

              :error ->
                {[{:namespace, name} | entries],
                 Map.put(namespaces, name, {description, [encoded]})}
            end
        end
      end)

    entries
    |> Enum.reverse()
    |> Enum.map(fn
      {:tool, encoded} -> encoded
      {:namespace, name} -> encode_namespace_tool(name, Map.fetch!(namespaces, name))
    end)
  end

  defp tool_namespace(%ReqLLM.Tool{} = tool) do
    options = ReqLLM.Tool.provider_options(tool, :openai)

    case option_value(options, :namespace) do
      name when is_binary(name) and name != "" ->
        {name, non_blank(option_value(options, :namespace_description))}

      _ ->
        nil
    end
  end

  defp tool_namespace(_tool), do: nil

  defp option_value(options, key),
    do: Map.get(options, key) || Map.get(options, Atom.to_string(key))

  defp non_blank(value) when is_binary(value) and value != "", do: value
  defp non_blank(_value), do: nil

  # The API requires a description on every namespace. Without a
  # `namespace_description` option, the namespace's name stands in.
  defp encode_namespace_tool(name, {description, tools}) do
    %{
      "type" => "namespace",
      "name" => name,
      "description" => description || "Tools for #{name}.",
      "tools" => Enum.reverse(tools)
    }
  end

  defp encode_tool_for_responses_api(%ReqLLM.Tool{strict: strict} = tool) do
    schema = ReqLLM.Tool.to_schema(tool)
    function_def = schema["function"]

    parameters = if tool.parameter_schema == [], do: nil, else: function_def["parameters"]
    params = normalize_tool_parameters(parameters, strict)

    openai_options = ReqLLM.Tool.provider_options(tool, :openai)

    %{
      "type" => "function",
      "name" => function_def["name"],
      "description" => function_def["description"],
      "parameters" => params,
      "strict" => strict
    }
    |> ReqLLM.Providers.OpenAI.Astra.put_async(openai_options)
    |> put_defer_loading(openai_options)
  end

  defp encode_tool_for_responses_api(tool_schema) when is_map(tool_schema) do
    tool_schema = stringify_keys(tool_schema)
    tool_type = tool_schema["type"]
    tool_type = if is_atom(tool_type), do: Atom.to_string(tool_type), else: tool_type

    if tool_type in @builtin_tool_types do
      Map.put(tool_schema, "type", tool_type)
    else
      function_def = tool_schema["function"]

      if function_def do
        function_def = stringify_keys(function_def)
        name = function_def["name"]
        description = function_def["description"]
        raw_params = function_def["parameters"]
        strict = tool_strict_flag(function_def, tool_schema)
        params = normalize_tool_parameters(raw_params, strict)

        %{
          "type" => "function",
          "name" => name,
          "description" => description,
          "parameters" => params,
          "strict" => strict
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(Map.merge(tool_schema, function_def))
      else
        name = tool_schema["name"]
        description = tool_schema["description"]
        raw_params = tool_schema["parameters"]
        strict = tool_strict_flag(tool_schema, tool_schema)
        params = normalize_tool_parameters(raw_params, strict)

        %{
          "type" => "function",
          "name" => name,
          "description" => description,
          "parameters" => params,
          "strict" => strict
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(tool_schema)
      end
    end
  end

  # `defer_loading: true` keeps a function out of context until the model
  # finds it through the `tool_search` built-in tool.
  defp put_defer_loading(function, %{defer_loading: true}),
    do: Map.put(function, "defer_loading", true)

  defp put_defer_loading(function, %{"defer_loading" => true}),
    do: Map.put(function, "defer_loading", true)

  defp put_defer_loading(function, _options), do: function

  defp tool_strict_flag(function_def, tool_schema) do
    case function_def["strict"] do
      strict when is_boolean(strict) -> strict
      _ -> tool_schema["strict"] != false
    end
  end

  defp normalize_tool_parameters(params, true), do: normalize_parameters_for_strict(params)
  defp normalize_tool_parameters(params, false), do: normalize_parameters(params)

  defp normalize_parameters_for_strict(nil) do
    %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    }
  end

  defp normalize_parameters_for_strict(params) when is_map(params) do
    stringified = stringify_keys(params)
    ReqLLM.Providers.OpenAI.AdapterHelpers.enforce_strict_recursive(stringified)
  end

  defp normalize_parameters(nil) do
    %{
      "type" => "object",
      "properties" => %{},
      "additionalProperties" => false
    }
  end

  defp normalize_parameters(params) when is_map(params) do
    stringify_keys(params)
  end

  @spec stringify_keys(map()) :: map()
  def stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      value = if is_map(v), do: stringify_keys(v), else: v
      {key, value}
    end)
  end

  @spec encode_tool_choice(term()) :: String.t() | map() | nil
  def encode_tool_choice(nil), do: nil

  def encode_tool_choice(%{type: "tool", name: name}) do
    %{"type" => "function", "name" => name}
  end

  def encode_tool_choice(%{type: "function", function: %{name: name}}) do
    %{"type" => "function", "name" => name}
  end

  def encode_tool_choice(%{"type" => "function", "function" => %{"name" => name}}) do
    %{"type" => "function", "name" => name}
  end

  def encode_tool_choice(:auto), do: "auto"
  def encode_tool_choice(:none), do: "none"
  def encode_tool_choice(:required), do: "required"
  def encode_tool_choice("auto"), do: "auto"
  def encode_tool_choice("none"), do: "none"
  def encode_tool_choice("required"), do: "required"
  def encode_tool_choice(_), do: nil
end
