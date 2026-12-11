defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.Shared do
  @moduledoc false

  @assistant_phases ["commentary", "final_answer"]
  @full_replay_types ~w(compaction reasoning_deadline current_time_reminder clock_call clock_call_output)
  @tool_search_types ~w(tool_search_call tool_search_output)

  def full_replay_types, do: @full_replay_types
  def tool_search_types, do: @tool_search_types
  def replayed_item_types, do: @full_replay_types ++ @tool_search_types

  @doc false
  def maybe_put_string(map, _key, nil), do: map
  def maybe_put_string(map, key, value), do: Map.put(map, key, value)

  @doc false
  def request_model(%ReqLLM.HTTP.Request{} = request) do
    ReqLLM.HTTP.Request.get_private(request, :req_llm_model) ||
      ReqLLM.HTTP.Request.get_private(request, :model) ||
      request.options[:req_llm_model]
  end

  def request_model(%{private: private, options: options})
      when is_map(private) and is_map(options) do
    Map.get(private, :req_llm_model) || Map.get(private, :model) || options[:req_llm_model]
  end

  def request_model(%{options: options}) when is_map(options) do
    options[:req_llm_model]
  end

  def request_model(_), do: nil

  @doc false
  def request_provider(request) do
    case request_model(request) do
      %{provider: provider} when is_atom(provider) -> provider
      _other -> :openai
    end
  end

  @doc false
  def lookup_request_model(request) do
    model_name = request.options[:model] || request.options[:id]

    if is_binary(model_name) and model_name != "" do
      case ReqLLM.model("openai:#{model_name}") do
        {:ok, model} -> model
        _ -> nil
      end
    else
      nil
    end
  end

  @doc false
  def stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      value = if is_map(v), do: stringify_keys(v), else: v
      {key, value}
    end)
  end

  @doc false
  def valid_assistant_phase?(phase) when phase in @assistant_phases, do: true
  def valid_assistant_phase?(_), do: false
end
