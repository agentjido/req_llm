defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.RequestEncoder do
  @moduledoc false

  import ReqLLM.Providers.OpenAI.ResponsesAPI.InputItems,
    only: [encode_input_items: 4, encode_tool_outputs: 1]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Shared,
    only: [maybe_put_string: 3, request_model: 1, request_provider: 1, stringify_keys: 1]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Tools,
    only: [encode_tool_choice: 1, encode_tools_if_any: 1, ensure_deep_research_tools: 2]

  alias ReqLLM.Providers.OpenAI.PersistentReasoning

  @reasoning_encrypted_content_include ["reasoning.encrypted_content"]

  @spec build_compact_body(ReqLLM.Context.t(), String.t(), map() | keyword(), map() | nil) ::
          map()
  def build_compact_body(context, model_name, opts, request \\ nil) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    provider_opts = opts_map[:provider_options] || []

    ReqLLM.Providers.OpenAI.MultiAgent.configuration(
      Map.put(opts_map, :operation, :compact),
      model_name
    )

    case provider_opts[:previous_response_id] do
      id when is_binary(id) and id != "" ->
        %{"model" => model_name, "previous_response_id" => id}

      _ ->
        input = encode_input_items(context, model_name, request_provider(request), true)
        %{"model" => model_name, "input" => input}
    end
  end

  def build_request_body(context, model_name, opts, request) do
    build_request_body(context, model_name, opts, request, request_provider(request))
  end

  def build_request_body(context, model_name, opts, request, target_provider) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    model = request_model(request) || opts_map[:req_llm_model] || %{id: model_name}
    ReqLLM.Providers.OpenAI.Astra.validate_options!(model, Map.to_list(opts_map))
    provider_opts = opts_map[:provider_options] || []

    store = Keyword.get(provider_opts, :store, default_store(model_name))

    previous_response_id = previous_response_id(store, opts_map, provider_opts, context)

    replay_output_items? = previous_response_id == nil

    input = encode_input_items(context, model_name, target_provider, replay_output_items?)

    # Only append explicit provider-supplied tool_outputs (e.g. for manual overrides).
    # Context-based tool outputs are now encoded inline above.
    input =
      case provider_opts[:tool_outputs] do
        outputs when is_list(outputs) and outputs != [] ->
          input ++ encode_tool_outputs(outputs)

        _ ->
          input
      end

    max_output_tokens =
      opts_map[:max_output_tokens] ||
        opts_map[:max_completion_tokens] ||
        opts_map[:max_tokens]

    temp_request = request || %{options: opts_map}

    tools = encode_tools_if_any(temp_request) |> ensure_deep_research_tools(temp_request)

    tool_choice = encode_tool_choice(opts_map[:tool_choice])
    reasoning = encode_reasoning(reasoning_input(opts_map, provider_opts))
    service_tier = opts_map[:service_tier] || provider_opts[:service_tier]
    persistent = PersistentReasoning.enabled?(opts_map)
    include = response_include(provider_opts, model_name, persistent)

    text_format = encode_text_format(provider_opts[:response_format], provider_opts[:verbosity])

    body =
      Map.new()
      |> Map.put("model", model_name)
      |> Map.put("input", input)
      |> maybe_put_string("stream", opts_map[:stream])
      |> maybe_put_string("max_output_tokens", max_output_tokens)
      |> maybe_put_string("reasoning", reasoning)
      |> put_nonreasoning_sampling(model_name, opts_map)
      |> maybe_put_string("tools", tools)
    |> PersistentReasoning.put_mode(persistent)
      |> maybe_put_string("tool_choice", tool_choice)
      |> maybe_put_string("parallel_tool_calls", opts_map[:parallel_tool_calls])
      |> maybe_put_string("service_tier", service_tier)
      |> maybe_put_string("max_tool_calls", provider_opts[:openai_max_tool_calls])
      |> maybe_put_string(
        "multi_agent",
        ReqLLM.Providers.OpenAI.MultiAgent.configuration(opts_map, model_name)
      )
      |> maybe_put_string("prompt_cache_key", provider_opts[:prompt_cache_key])
      |> maybe_put_string("prompt_cache_options", provider_opts[:prompt_cache_options])
      |> maybe_put_string("access_programs", access_programs!(opts_map, provider_opts))
      |> maybe_put_string("include", include)
      |> maybe_put_string("text", text_format)
      |> maybe_put_string(
        "context_management",
        encode_context_management(provider_opts[:context_management])
      )

    body =
      if previous_response_id do
        body
        |> Map.put("previous_response_id", previous_response_id)
        |> maybe_put_store_true(store)
      else
        body
      end

    if store == false do
      Map.put(body, "store", false)
    else
      body
    end
  end

  defp put_nonreasoning_sampling(body, model_name, opts) do
    if ReqLLM.Providers.OpenAI.AdapterHelpers.gpt6_model?(model_name) and
         not ReqLLM.Providers.OpenAI.AdapterHelpers.required_reasoning_model?(model_name) and
         get_in(body, ["reasoning", "effort"]) == "none" do
      body
      |> maybe_put_string("temperature", opts[:temperature])
      |> maybe_put_string("top_p", opts[:top_p])
    else
      body
    end
  end

  defp include_previous_response_id?(false, %{responses_transport: :websocket}), do: true
  defp include_previous_response_id?(false, _opts), do: false
  defp include_previous_response_id?(_store, _opts), do: true

  defp previous_response_id(false, %{responses_transport: :background}, provider_opts, _context),
    do: provider_opts[:previous_response_id]

  defp previous_response_id(store, opts, provider_opts, context) do
    if include_previous_response_id?(store, opts) do
      provider_opts[:previous_response_id] || extract_previous_response_id_from_context(context)
    end
  end

  defp maybe_put_store_true(body, false), do: body
  defp maybe_put_store_true(body, _store), do: Map.put(body, "store", true)

  defp default_store(model_name) do
    !ReqLLM.Providers.OpenAI.AdapterHelpers.codex_model?(model_name)
  end

  defp response_include(provider_opts, _model_name, true) do
    Enum.uniq(Keyword.get(provider_opts, :include, []) ++ @reasoning_encrypted_content_include)
  end

  defp response_include(provider_opts, model_name, _persistent) do
    cond do
      Keyword.has_key?(provider_opts, :include) ->
        provider_opts[:include]

      ReqLLM.Providers.OpenAI.AdapterHelpers.reasoning_model?(model_name) ->
        @reasoning_encrypted_content_include

      true ->
        nil
    end
  end

  defp access_programs!(opts, provider_opts) do
    selection =
      case Keyword.fetch(provider_opts, :access_programs) do
        :error -> Map.fetch(opts, :access_programs)
        value -> value
      end

    with {:ok, programs} <- selection,
         {:ok, normalized_programs} <- ReqLLM.Providers.OpenAI.validate_access_programs(programs) do
      normalized_programs
    else
      :error ->
        nil

      {:error, message} ->
        raise ReqLLM.Error.Invalid.Parameter,
          parameter: "invalid access_programs value, #{message}"
    end
  end

  # Extract the most recent response_id from assistant messages.
  # This should be the LAST assistant message, not specifically one with tool_calls.
  # The response_id creates a chain: A -> B -> C, and we need to continue from the
  # most recent response in the chain.
  defp extract_previous_response_id_from_context(context) do
    context.messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      case msg do
        %{role: :assistant, metadata: %{response_id: id}} when is_binary(id) ->
          id

        _ ->
          nil
      end
    end)
  end

  defp reasoning_input(opts_map, provider_opts) do
    effort = opts_map[:reasoning_effort]
    summary = provider_opts[:reasoning_summary]
    context = provider_opts[:reasoning_context]

    cond do
      is_nil(effort) and is_nil(summary) and is_nil(context) -> nil
      is_nil(summary) and is_nil(context) -> effort
      true -> %{effort: effort, summary: summary, context: context}
    end
  end

  defp encode_reasoning(nil), do: nil

  defp encode_reasoning(effort) when is_atom(effort),
    do: %{"effort" => Atom.to_string(effort)}

  defp encode_reasoning(effort) when is_binary(effort), do: %{"effort" => effort}

  defp encode_reasoning(%{effort: effort, summary: summary} = input) do
    %{}
    |> maybe_put_reasoning_key("effort", encode_reasoning_value(effort))
    |> maybe_put_reasoning_key("summary", encode_reasoning_value(summary))
    |> maybe_put_reasoning_key("context", encode_reasoning_value(input[:context]))
    |> case do
      empty when map_size(empty) == 0 -> nil
      reasoning -> reasoning
    end
  end

  defp encode_reasoning(_), do: nil

  defp encode_context_management(entries) when is_list(entries) and entries != [] do
    Enum.map(entries, &stringify_keys(Map.new(&1)))
  end

  defp encode_context_management(_), do: nil

  defp encode_reasoning_value(nil), do: nil
  defp encode_reasoning_value(value) when is_atom(value), do: Atom.to_string(value)
  defp encode_reasoning_value(value) when is_binary(value), do: value
  defp encode_reasoning_value(_), do: nil

  defp maybe_put_reasoning_key(map, _key, nil), do: map
  defp maybe_put_reasoning_key(map, key, value), do: Map.put(map, key, value)

  def encode_text_format(response_format, verbosity \\ nil)

  def encode_text_format(nil, nil), do: nil

  def encode_text_format(nil, verbosity) do
    %{"verbosity" => normalize_verbosity(verbosity)}
  end

  def encode_text_format(response_format, verbosity) when is_map(response_format) do
    response_format = stringify_keys(response_format)
    type = response_format["type"]

    base =
      case type do
        "json_schema" ->
          json_schema = stringify_keys(response_format["json_schema"])
          schema = ReqLLM.Schema.to_json(json_schema["schema"])

          %{
            "format" => %{
              "type" => "json_schema",
              "name" => json_schema["name"],
              "strict" => json_schema["strict"],
              "schema" => schema
            }
          }

        _ ->
          %{}
      end

    case {base, verbosity} do
      {b, nil} when map_size(b) == 0 -> nil
      {b, v} when map_size(b) == 0 -> %{"verbosity" => normalize_verbosity(v)}
      {b, nil} -> b
      {b, v} -> Map.put(b, "verbosity", normalize_verbosity(v))
    end
  end

  defp normalize_verbosity(v) when is_atom(v), do: Atom.to_string(v)
  defp normalize_verbosity(v) when is_binary(v), do: v
end
