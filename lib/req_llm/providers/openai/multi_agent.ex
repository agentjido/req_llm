defmodule ReqLLM.Providers.OpenAI.MultiAgent do
  @moduledoc false

  alias ReqLLM.Providers.OpenAI.Astra

  @beta "responses_multi_agent=v1"

  @spec configuration(map() | keyword(), String.t() | nil) :: map() | nil
  def configuration(opts, model_name) do
    opts = Map.new(opts)
    provider_opts = Map.new(opts[:provider_options] || [])
    value = opts[:multi_agent] || provider_opts[:multi_agent]
    normalize(value, model_name, Map.merge(provider_opts, opts))
  end

  @spec validate_body!(map(), String.t() | nil) :: map()
  def validate_body!(body, model_name) do
    configuration(
      %{
        multi_agent: body["multi_agent"],
        reasoning_summary: get_in(body, ["reasoning", "summary"]),
        max_tool_calls: body["max_tool_calls"]
      },
      model_name
    )

    if get_in(body, ["multi_agent", "enabled"]) == true and
         body["parallel_tool_calls"] == true and
         Enum.any?(body["tools"] || [], &(&1["async"] == true)) do
      Astra.invalid!("Multi-agent async tools cannot use parallel tool calls")
    end

    body
  end

  @spec headers(map() | keyword(), String.t() | nil) :: [{String.t(), String.t()}]
  def headers(opts, model_name) do
    case configuration(opts, model_name) do
      %{"enabled" => true} -> [{"OpenAI-Beta", @beta}]
      _ -> []
    end
  end

  @spec put_http_header(Req.Request.t(), String.t() | nil) :: Req.Request.t()
  def put_http_header(request, model_name) do
    Enum.reduce(headers(request.options, model_name), request, fn {key, value}, req ->
      existing = Req.Request.get_header(req, key)
      values = Enum.uniq(existing ++ [value])
      Req.Request.put_header(req, key, Enum.join(values, ","))
    end)
  end

  @spec agent(map()) :: term()
  def agent(item), do: item["agent"] || item[:agent]

  @spec metadata(map()) :: %{optional(:agent) => term()}
  def metadata(item) do
    case agent(item) do
      nil -> %{}
      attribution -> %{agent: attribution}
    end
  end

  @spec root_item?(map()) :: boolean()
  def root_item?(item) do
    case agent(item) do
      %{"agent_name" => name} -> name == "/root"
      %{agent_name: name} -> name == "/root"
      _ -> true
    end
  end

  @spec rendered_items([map()]) :: [map()]
  def rendered_items(items) do
    Enum.filter(items, fn item ->
      item["type"] not in ["message", "reasoning"] or root_item?(item)
    end)
  end

  @spec attributed?([map()]) :: boolean()
  def attributed?(items), do: Enum.any?(items, &(agent(&1) != nil))

  @spec stamp_chunks([ReqLLM.StreamChunk.t()], term()) :: [ReqLLM.StreamChunk.t()]
  def stamp_chunks(chunks, data) when is_map(data) do
    attribution = agent(data) || agent(data["item"] || data[:item] || %{})

    if attribution do
      if chunks == [] do
        [ReqLLM.StreamChunk.meta(%{agent: attribution, multi_agent_event: data})]
      else
        Enum.map(chunks, fn chunk ->
          %{chunk | metadata: Map.put(chunk.metadata, :agent, attribution)}
        end)
      end
    else
      chunks
    end
  end

  def stamp_chunks(chunks, _data), do: chunks

  @spec rendered_chunks([ReqLLM.StreamChunk.t()]) :: [ReqLLM.StreamChunk.t()]
  def rendered_chunks(chunks) do
    Enum.filter(chunks, fn chunk ->
      chunk.type not in [:content, :thinking, :content_part] or root_item?(chunk.metadata)
    end)
  end

  defp normalize(nil, _model, _opts), do: nil

  defp normalize(value, model, opts) when is_map(value) or is_list(value) do
    value = Map.new(value, fn {key, val} -> {to_string(key), val} end)

    if Enum.any?(Map.keys(value), &(&1 not in ~w(enabled max_concurrent_subagents))) do
      Astra.invalid!("Unsupported multi_agent option")
    end

    unless is_boolean(value["enabled"]) do
      Astra.invalid!("multi_agent.enabled must be a boolean")
    end

    limit = value["max_concurrent_subagents"]

    if limit != nil and (not is_integer(limit) or limit < 1) do
      Astra.invalid!("multi_agent.max_concurrent_subagents must be a positive integer")
    end

    if value["enabled"] do
      unless supported_model?(model),
        do: Astra.invalid!("Multi-agent requires GPT-6.1 Sol or GPT-5.6")

      if opts[:operation] == :compact, do: Astra.invalid!("Multi-agent does not support compact")

      if opts[:max_tool_calls] != nil do
        Astra.invalid!("Multi-agent does not support max_tool_calls")
      end

      if opts[:reasoning_summary] != nil do
        Astra.invalid!("Multi-agent does not support reasoning summaries")
      end
    end

    value
  end

  defp normalize(_value, _model, _opts),
    do: Astra.invalid!("multi_agent must be a map or keyword list")

  defp supported_model?("gpt-6.1-sol"), do: true
  defp supported_model?(<<"gpt-6.1-sol-", _::binary>>), do: true
  defp supported_model?("gpt-5.6"), do: true
  defp supported_model?(<<"gpt-5.6-", _::binary>>), do: true
  defp supported_model?(_), do: false
end
