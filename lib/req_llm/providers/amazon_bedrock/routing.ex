defmodule ReqLLM.Providers.AmazonBedrock.Routing do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.Endpoint,
    only: [compatible_api?: 1, mantle_base_path: 2, path_model_id: 2, provider_option: 2]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [
      call_formatter: 3,
      get_formatter_module: 1,
      get_model_family: 1,
      model_family: 1,
      openai_model_id: 1,
      request_model_id: 1
    ]

  @dialyzer :no_match

  @doc false

  def flatten_provider_options(opts) do
    case Keyword.get(opts, :provider_options) do
      provider_opts when is_list(provider_opts) -> Keyword.merge(opts, provider_opts)
      provider_opts when is_map(provider_opts) -> Keyword.merge(opts, Map.to_list(provider_opts))
      _provider_opts -> opts
    end
  end

  @doc false

  def routable_model_id?("arn:" <> _), do: true
  def routable_model_id?(model_id) when is_binary(model_id), do: model_family(model_id) != nil
  def routable_model_id?(_model_id), do: false

  @doc false

  def route_wire_protocol(_formatter, :converse), do: :bedrock_converse

  def route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Anthropic, _model_family),
    do: :anthropic_messages

  def route_wire_protocol(ReqLLM.Providers.AmazonBedrock.OpenAI, _model_family),
    do: :openai_chat

  def route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Responses, _model_family),
    do: :openai_responses

  def route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Meta, _model_family),
    do: :bedrock_meta_llama

  def route_wire_protocol(_formatter, _model_family), do: :provider

  @doc false

  def route(:mantle, model, _use_converse, _stream?, opts) do
    compatible_route(model, mantle_base_path(request_model_id(model), opts))
  end

  def route(:runtime, model, use_converse, stream?, opts) do
    if compatible_api?(opts),
      do: compatible_route(model, "/openai/v1"),
      else: native_route(model, use_converse, stream?, opts)
  end

  defp compatible_route(model, openai_base_path) do
    case mantle_wire(model) do
      :messages ->
        {"/anthropic/v1/messages", ReqLLM.Providers.AmazonBedrock.Anthropic, "anthropic"}

      :responses ->
        {openai_base_path <> "/responses", ReqLLM.Providers.AmazonBedrock.Responses, "openai"}

      :chat_completions ->
        {openai_base_path <> "/chat/completions", ReqLLM.Providers.AmazonBedrock.OpenAI, "openai"}
    end
  end

  defp native_route(model, true = _use_converse, stream?, opts) do
    model_id = request_model_id(model)
    path_id = path_model_id(model_id, opts)

    path =
      if stream?,
        do: "/model/#{path_id}/converse-stream",
        else: "/model/#{path_id}/converse"

    family_formatter = get_formatter_module(get_model_family(model_id))

    formatter =
      if function_exported?(family_formatter, :requires_converse_api?, 0) and
           call_formatter(family_formatter, :requires_converse_api?, []) do
        family_formatter
      else
        ReqLLM.Providers.AmazonBedrock.Converse
      end

    {path, formatter, :converse}
  end

  defp native_route(model, false = _use_converse, stream?, opts) do
    model_id = request_model_id(model)
    path_id = path_model_id(model_id, opts)

    path =
      if stream?,
        do: "/model/#{path_id}/invoke-with-response-stream",
        else: "/model/#{path_id}/invoke"

    family = get_model_family(model_id)
    {path, get_formatter_module(family), family}
  end

  @doc false
  def mantle_wire(model) do
    model_id = request_model_id(model)

    cond do
      get_model_family(model_id) == "anthropic" -> :messages
      mantle_responses_model?(model) -> :responses
      true -> :chat_completions
    end
  end

  @doc false

  def mantle_responses_model?(model) do
    model_id = request_model_id(model)
    openai_model_id = openai_model_id(model_id)

    if mantle_chat_completions_model?(model_id, openai_model_id) do
      false
    else
      case provider_shape(model) do
        "responses" -> true
        "chat_completions" -> false
        "chat" -> false
        _ -> ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(openai_model_id)
      end
    end
  end

  defp mantle_chat_completions_model?(model_id, openai_model_id) do
    String.starts_with?(openai_model_id, "gpt-oss") or
      String.starts_with?(model_id, "google.gemma-4")
  end

  defp provider_shape(%LLMDB.Model{extra: extra}) when is_map(extra) do
    case Map.get(extra, :provider) || Map.get(extra, "provider") do
      provider when is_map(provider) -> Map.get(provider, :shape) || Map.get(provider, "shape")
      _ -> nil
    end
  end

  defp provider_shape(_), do: nil

  @doc false

  def route_headers(:mantle, model_family, opts), do: compatible_headers(model_family, opts)

  def route_headers(:runtime, model_family, opts) do
    if compatible_api?(opts),
      do: compatible_headers(model_family, opts) ++ guardrail_headers(opts),
      else: native_headers(model_family, opts)
  end

  defp compatible_headers("anthropic", opts) do
    project_header("anthropic-workspace-id", opts) ++
      ReqLLM.Providers.AmazonBedrock.Anthropic.mantle_headers(opts)
  end

  defp compatible_headers(_openai, opts), do: project_header("openai-project", opts)

  defp native_headers(:converse, _opts), do: []
  defp native_headers(_model_family, opts), do: guardrail_headers(opts)

  @doc false

  def put_service_tier(body, _model_family, tier) when tier in [nil, "default"], do: body

  def put_service_tier(body, :converse, tier),
    do: Map.put(body, "serviceTier", %{"type" => tier})

  def put_service_tier(body, _model_family, tier), do: Map.put(body, "service_tier", tier)

  defp guardrail_headers(opts) do
    case provider_option(opts, :guardrail_identifier) do
      nil ->
        []

      identifier ->
        version =
          provider_option(opts, :guardrail_version) ||
            raise ArgumentError, "guardrail_version is required when guardrail_identifier is set"

        [
          {"x-amzn-bedrock-guardrailidentifier", identifier},
          {"x-amzn-bedrock-guardrailversion", version}
        ] ++ trace_header(provider_option(opts, :guardrail_trace))
    end
  end

  defp trace_header(nil), do: []
  defp trace_header(trace), do: [{"x-amzn-bedrock-trace", String.upcase(trace)}]

  defp project_header(name, opts) do
    case provider_option(opts, :project) do
      nil -> []
      project -> [{name, project}]
    end
  end

  # Private helper: Determine whether to use Converse API
  @doc false
  def determine_use_converse(model_id, opts) do
    not compatible_api?(opts) and runtime_use_converse?(model_id, opts)
  end

  defp runtime_use_converse?(model_id, opts) do
    # Check if model's formatter requires Converse API
    model_family = get_model_family(model_id)
    formatter = get_formatter_module(model_family)

    requires_converse =
      function_exported?(formatter, :requires_converse_api?, 0) &&
        call_formatter(formatter, :requires_converse_api?, [])

    # Check if formatter is Converse (fallback for unsupported families)
    is_fallback_to_converse = formatter == ReqLLM.Providers.AmazonBedrock.Converse

    use_converse_opt = provider_option(opts, :use_converse)

    case use_converse_opt do
      true ->
        true

      false ->
        false

      nil ->
        has_tools = opts[:tools] != nil and opts[:tools] != []
        has_tool_search = is_map(provider_option(opts, :tool_search))

        cond do
          requires_converse or is_fallback_to_converse ->
            true

          has_tool_search ->
            false

          true ->
            has_tools
        end
    end
  end
end
