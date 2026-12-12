defmodule ReqLLM.Providers.OpenAI.AdapterHelpers do
  @moduledoc """
  Shared helper functions for OpenAI-compatible model adapters (Azure, etc.).

  These functions handle OpenAI-specific request formatting that is shared
  across providers hosting OpenAI models.
  """

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  @doc false
  @spec add_stream_options(map(), keyword() | map()) :: map()
  def add_stream_options(body, opts) do
    if opts[:stream], do: Map.put(body, :stream_options, %{include_usage: true}), else: body
  end

  @doc false
  def format_chat_request(model, context, opts) do
    operation = opts[:operation] || :chat

    {context, opts} =
      if operation == :object do
        ReqLLM.Provider.StructuredOutput.with_context_tool(context, opts, :function)
      else
        {context, opts}
      end

    tools = opts[:tools] || Map.get(context, :tools, [])

    build_opts =
      opts
      |> Keyword.drop([:model, :tools, :operation])
      |> Keyword.merge(operation: operation, tools: tools)

    operation
    |> ReqLLM.Provider.Defaults.default_build_body(model, context, build_opts)
    |> translate_tool_choice_format()
  end

  @doc """
  Translates ReqLLM's tool_choice format to OpenAI's function format.

  ReqLLM uses `%{type: "tool", name: "tool_name"}` for specific tool selection.
  OpenAI requires `%{type: "function", function: %{name: "tool_name"}}`.

  Handles both atom and string key maps.
  """
  @spec translate_tool_choice_format(map()) :: map()
  def translate_tool_choice_format(body) do
    case body do
      %{tool_choice: choice} -> %{body | tool_choice: named_function_choice(choice)}
      %{"tool_choice" => choice} -> %{body | "tool_choice" => named_function_choice(choice)}
      _ -> body
    end
  end

  defp named_function_choice(%{type: "tool", name: name}) when is_binary(name),
    do: %{type: "function", function: %{name: name}}

  defp named_function_choice(%{"type" => "tool", "name" => name}) when is_binary(name),
    do: %{"type" => "function", "function" => %{"name" => name}}

  defp named_function_choice(choice), do: choice

  @doc """
  Adds strict mode settings to tools that have `strict: true` on their function.

  For tools with strict mode enabled:
  - Sets `additionalProperties: false` on the parameters schema
  - Makes all properties required
  """
  @spec add_strict_to_tools(map()) :: map()
  def add_strict_to_tools(body) do
    tools = body[:tools]

    if tools && is_list(tools) do
      updated_tools =
        Enum.map(tools, fn tool ->
          function = tool["function"]

          if function && function["strict"] do
            function_with_strict =
              if is_map_key(tool, :function) do
                function
                |> Map.put(:strict, true)
                |> ensure_all_properties_required()
              else
                function
                |> Map.put("strict", true)
                |> ensure_all_properties_required()
              end

            if is_map_key(tool, :function) do
              Map.put(tool, :function, function_with_strict)
            else
              Map.put(tool, "function", function_with_strict)
            end
          else
            tool
          end
        end)

      if is_map_key(body, :tools) do
        Map.put(body, :tools, updated_tools)
      else
        Map.put(body, "tools", updated_tools)
      end
    else
      body
    end
  end

  @doc """
  Ensures all properties in a function's parameters schema are required.

  Also sets `additionalProperties: false` for strict JSON schema compliance.
  """
  @spec ensure_all_properties_required(map()) :: map()
  def ensure_all_properties_required(function) do
    params = function["parameters"]

    if params do
      updated_params = enforce_strict_recursive(params)

      if is_map_key(function, :parameters) do
        Map.put(function, :parameters, updated_params)
      else
        Map.put(function, "parameters", updated_params)
      end
    else
      function
    end
  end

  @doc false
  @spec enforce_strict_recursive(map() | any()) :: map() | any()
  def enforce_strict_recursive(%{"type" => "object", "properties" => properties} = schema)
      when is_map(properties) do
    updated_properties =
      Map.new(properties, fn {k, v} -> {k, enforce_strict_recursive(v)} end)

    schema
    |> Map.put("properties", updated_properties)
    |> Map.put("required", Map.keys(properties) |> Enum.map(&to_string/1))
    |> Map.put("additionalProperties", false)
    |> maybe_recurse_defs()
  end

  def enforce_strict_recursive(%{"type" => "object", "patternProperties" => patterns} = schema)
      when is_map(patterns) do
    updated_patterns =
      Map.new(patterns, fn {k, v} -> {k, enforce_strict_recursive(v)} end)

    schema
    |> Map.put("patternProperties", updated_patterns)
    |> Map.put_new("properties", %{})
    |> Map.put("required", [])
    |> Map.put("additionalProperties", false)
    |> maybe_recurse_defs()
  end

  def enforce_strict_recursive(%{"type" => "array", "items" => items} = schema)
      when is_map(items) do
    Map.put(schema, "items", enforce_strict_recursive(items))
  end

  def enforce_strict_recursive(%{"anyOf" => variants} = schema) when is_list(variants) do
    Map.put(schema, "anyOf", Enum.map(variants, &enforce_strict_recursive/1))
  end

  def enforce_strict_recursive(%{"oneOf" => variants} = schema) when is_list(variants) do
    Map.put(schema, "oneOf", Enum.map(variants, &enforce_strict_recursive/1))
  end

  def enforce_strict_recursive(%{} = schema) do
    if annotation_only_schema?(schema) do
      schema
      |> Map.put("type", "object")
      |> Map.put("properties", %{})
      |> Map.put("required", [])
      |> Map.put("additionalProperties", false)
      |> maybe_recurse_defs()
    else
      schema
    end
  end

  def enforce_strict_recursive(schema), do: schema

  # Annotation-only schemas such as %{"description" => "..."} are valid JSON Schema
  # unrestricted subschemas, but OpenAI strict tool schemas reject subschemas without an
  # assertion/applicator keyword. In strict OpenAI mode, represent them as empty strict objects.
  @schema_shape_keys ["type", "anyOf", "oneOf", "allOf", "$ref", "const", "enum"]
  @annotation_keys ["description", "title", "default", "examples"]

  defp annotation_only_schema?(schema) do
    map_size(schema) > 0 and
      not Enum.any?(@schema_shape_keys, &Map.has_key?(schema, &1)) and
      Enum.all?(Map.keys(schema), &(&1 in @annotation_keys))
  end

  defp maybe_recurse_defs(%{"$defs" => defs} = schema) when is_map(defs) do
    updated_defs = Map.new(defs, fn {k, v} -> {k, enforce_strict_recursive(v)} end)
    Map.put(schema, "$defs", updated_defs)
  end

  defp maybe_recurse_defs(schema), do: schema

  @doc """
  Checks if a model ID should default to the Responses API.

  This includes reasoning/codex families plus GPT-4.1 and GPT-4o models, which
  support Responses even when older metadata has not been updated yet.

  Search-preview models are excluded: OpenAI serves them only on Chat
  Completions, so inferring Responses for them yields a 404.
  """
  @spec responses_model?(term()) :: boolean()
  def responses_model?(model_id) when is_binary(model_id) do
    not search_preview_model?(model_id) and
      (reasoning_model?(model_id) || gpt41_model?(model_id) || gpt4o_model?(model_id))
  end

  def responses_model?(_), do: false

  @doc """
  Checks if a model ID is an OpenAI `*-search-preview` model.

  These models are Chat Completions only, and enable web search through the
  `web_search_options` body field rather than a tool entry.
  """
  @spec search_preview_model?(term()) :: boolean()
  def search_preview_model?(model_id) when is_binary(model_id),
    do: String.contains?(model_id, "search-preview")

  def search_preview_model?(_), do: false

  @doc """
  Checks if a model ID corresponds to an OpenAI reasoning model.

  Reasoning models (o-series, gpt-5, gpt-6-astra, codex) require special handling:
  - Use `max_completion_tokens` instead of `max_tokens`
  - Support `reasoning_effort` parameter

  Note: gpt-5-chat-latest is a non-reasoning variant that uses standard conventions.
  """
  @spec reasoning_model?(term()) :: boolean()
  def reasoning_model?(model_id) when is_binary(model_id) do
    o_series_model?(model_id) || gpt5_model?(model_id) || gpt6_model?(model_id) ||
      codex_model?(model_id)
  end

  def reasoning_model?(_), do: false

  @doc "Checks if model is an o-series reasoning model (o1, o3, o4)."
  @spec o_series_model?(term()) :: boolean()
  def o_series_model?(<<"o1", _::binary>>), do: true
  def o_series_model?(<<"o3", _::binary>>), do: true
  def o_series_model?(<<"o4", _::binary>>), do: true
  def o_series_model?(_), do: false

  @doc "Checks if model is a GPT-4.1 model."
  @spec gpt41_model?(term()) :: boolean()
  def gpt41_model?(<<"gpt-4.1", _::binary>>), do: true
  def gpt41_model?(_), do: false

  @doc "Checks if model is a GPT-4o family model."
  @spec gpt4o_model?(term()) :: boolean()
  def gpt4o_model?(<<"gpt-4o", _::binary>>), do: true
  def gpt4o_model?("chatgpt-4o-latest"), do: true
  def gpt4o_model?(_), do: false

  @doc "Checks if model is a GPT-5 reasoning model (excludes gpt-5-chat-latest)."
  @spec gpt5_model?(term()) :: boolean()
  def gpt5_model?("gpt-5-chat-latest"), do: false
  def gpt5_model?(<<"gpt-5", _::binary>>), do: true
  def gpt5_model?(_), do: false

  @doc "Checks if model is a GPT-6 Astra reasoning model."
  @spec gpt6_astra_model?(term()) :: boolean()
  def gpt6_astra_model?("gpt-6-astra"), do: true
  def gpt6_astra_model?(<<"gpt-6-astra-", _::binary>>), do: true
  def gpt6_astra_model?(model_id), do: gpt63_astra_model?(model_id)

  @doc "Checks for GPT-6.3 Astra and its snapshots."
  @spec gpt63_astra_model?(term()) :: boolean()
  def gpt63_astra_model?("gpt-6.3-astra"), do: true
  def gpt63_astra_model?("gpt-6.3-astra-" <> _), do: true
  def gpt63_astra_model?(_), do: false

  @doc "Checks if a model is in the GPT-6 reasoning family."
  @spec gpt6_model?(term()) :: boolean()
  def gpt6_model?("gpt-6-sol"), do: true
  def gpt6_model?("gpt-6-luna"), do: true
  def gpt6_model?("gpt-6.1-sol"), do: true
  def gpt6_model?(<<"gpt-6-sol-", _::binary>>), do: true
  def gpt6_model?(<<"gpt-6-luna-", _::binary>>), do: true
  def gpt6_model?(<<"gpt-6.1-sol-", _::binary>>), do: true
  def gpt6_model?(model_id), do: gpt6_astra_model?(model_id)

  @doc "Checks if a GPT-6 model requires a nonzero reasoning effort."
  @spec required_reasoning_model?(term()) :: boolean()
  def required_reasoning_model?("gpt-6.1-sol"), do: true
  def required_reasoning_model?(<<"gpt-6.1-sol-", _::binary>>), do: true
  def required_reasoning_model?(model_id), do: gpt6_astra_model?(model_id)

  @doc "Checks if model is a GPT-5 Pro model."
  @spec gpt5_pro_model?(term()) :: boolean()
  def gpt5_pro_model?(<<"gpt-5", rest::binary>>), do: String.contains?(rest, "-pro")
  def gpt5_pro_model?(_), do: false

  @doc "Checks if model is a Codex model (codex-mini, gpt-5-codex, etc.)."
  @spec codex_model?(term()) :: boolean()
  def codex_model?(<<"codex", _::binary>>), do: true
  def codex_model?(model_id) when is_binary(model_id), do: String.contains?(model_id, "-codex")
  def codex_model?(_), do: false

  @doc "Checks if model is a DeepSeek model."
  @spec deepseek_model?(term()) :: boolean()
  def deepseek_model?(<<"deepseek", _::binary>>), do: true
  def deepseek_model?(_), do: false

  @doc """
  Adds appropriate token limit parameters based on model type.

  For reasoning models (o1, o3, o4, gpt-5):
  - Uses `max_completion_tokens` instead of `max_tokens`
  - Falls back to `max_tokens` value if `max_completion_tokens` not specified

  For standard models:
  - Uses `max_tokens` and optionally `max_completion_tokens`

  Cleans up any existing token limit keys to ensure consistent state.
  """
  @spec add_token_limits(map(), String.t(), keyword()) :: map()
  def add_token_limits(body, model_id, opts) do
    body =
      body
      |> Map.drop([:max_tokens, "max_tokens", :max_completion_tokens, "max_completion_tokens"])

    if reasoning_model?(model_id) do
      maybe_put(body, :max_completion_tokens, opts[:max_completion_tokens] || opts[:max_tokens])
    else
      body
      |> maybe_put(:max_tokens, opts[:max_tokens])
      |> maybe_put(:max_completion_tokens, opts[:max_completion_tokens])
    end
  end

  @doc """
  Adds parallel_tool_calls option to the request body.

  Checks multiple option sources for the value:
  - `opts[:parallel_tool_calls]`
  - `provider_opts[:openai_parallel_tool_calls]`
  - `provider_opts[:parallel_tool_calls]`
  """
  @spec add_parallel_tool_calls(map(), keyword(), keyword()) :: map()
  def add_parallel_tool_calls(body, opts, provider_opts) do
    ptc =
      opts[:parallel_tool_calls] ||
        provider_opts[:openai_parallel_tool_calls] ||
        provider_opts[:parallel_tool_calls]

    maybe_put(body, :parallel_tool_calls, ptc)
  end

  @doc """
  Adds response_format to the request body with schema normalization.

  Handles json_schema response formats by converting ReqLLM schema DSL
  to JSON Schema format and enforcing strict OpenAI JSON Schema requirements
  when `strict: true` is set. Supports both atom and string key maps.
  """
  @spec add_response_format(map(), keyword()) :: map()
  def add_response_format(body, provider_opts) do
    response_format = provider_opts[:response_format]

    normalized =
      case response_format do
        %{type: "json_schema", json_schema: %{schema: schema, strict: true}} = m
        when is_list(schema) ->
          put_in(
            m,
            [:json_schema, :schema],
            schema |> ReqLLM.Schema.to_json() |> enforce_strict_recursive()
          )

        %{type: "json_schema", json_schema: %{schema: schema}} = m when is_list(schema) ->
          put_in(m, [:json_schema, :schema], ReqLLM.Schema.to_json(schema))

        %{
          "type" => "json_schema",
          "json_schema" => %{"strict" => true, "schema" => schema} = json_schema
        } = m
        when is_list(schema) ->
          schema = schema |> ReqLLM.Schema.to_json() |> enforce_strict_recursive()
          %{m | "json_schema" => Map.put(json_schema, "schema", schema)}

        %{
          "type" => "json_schema",
          "json_schema" => %{"strict" => true, "schema" => schema} = json_schema
        } = m
        when is_map(schema) ->
          %{m | "json_schema" => Map.put(json_schema, "schema", enforce_strict_recursive(schema))}

        %{"type" => "json_schema", "json_schema" => %{"schema" => schema}} = m
        when is_list(schema) ->
          js = ReqLLM.Schema.to_json(schema)
          %{m | "json_schema" => Map.put(m["json_schema"], "schema", js)}

        _ ->
          response_format
      end

    body
    |> Map.drop(["response_format", :response_format])
    |> maybe_put(:response_format, normalized)
  end
end
