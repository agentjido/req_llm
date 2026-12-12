defmodule ReqLLM.Providers.AmazonBedrock.StreamDecoder do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [get_formatter_module: 1, get_model_family: 1]

  import ReqLLM.Providers.AmazonBedrock.Routing, only: [mantle_wire: 1]

  alias ReqLLM.Providers.AmazonBedrock.AWSEventStream

  @dialyzer :no_match

  def parse_stream_protocol(chunk, buffer) do
    data = (buffer || "") <> chunk

    case AWSEventStream.parse_binary(data) do
      {:ok, events, rest} ->
        {:ok, events, rest}

      {:incomplete, incomplete_data} ->
        {:incomplete, incomplete_data}

      {:error, reason} ->
        require Logger

        Logger.error("Bedrock parse error: #{inspect(reason)}")
        {:error, reason}
    end
  end

  def decode_stream_event(%{exception: type, payload: payload}, _model) do
    [stream_exception_chunk(type, payload)]
  end

  def decode_stream_event(%{data: _} = event, model) do
    {chunks, _state} = decode_stream_event(event, model, init_stream_state(model))
    chunks
  end

  def decode_stream_event(event, model) when is_map(event) do
    model_id = model.provider_model_id || model.id

    formatter =
      if converse_event?(event) do
        ReqLLM.Providers.AmazonBedrock.Converse
      else
        model_family = get_model_family(model_id)
        get_formatter_module(model_family)
      end

    decode_formatter_stream_event(formatter, event) ++ guardrail_stream_chunks(event)
  end

  def decode_stream_event(_data, _model) do
    []
  end

  def init_stream_state(model, _opts) do
    family = get_model_family(model.provider_model_id || model.id)
    %{formatter: get_formatter_module(family), state: initial_state(family)}
  end

  def init_stream_state(model) do
    model_id = model.provider_model_id || model.id

    initial_state(get_model_family(model_id))
  end

  defp initial_state("anthropic"), do: ReqLLM.Providers.Anthropic.Response.init_stream_state()
  defp initial_state(_family), do: nil

  def decode_stream_event(event, model, %{formatter: formatter, state: state} = bound) do
    {chunks, state} = decode_bound(event, model, formatter, state)
    {chunks, %{bound | state: state}}
  end

  def decode_stream_event(%{exception: type, payload: payload}, _model, state) do
    {[stream_exception_chunk(type, payload)], state}
  end

  def decode_stream_event(%{data: %{"choices" => _}} = event, model, state) do
    model_id = model.provider_model_id || model.id
    openai = %{model | id: model_id, provider: :openai}
    {ReqLLM.Provider.Defaults.default_decode_stream_event(event, openai), state}
  end

  def decode_stream_event(%{data: _} = event, model, state) do
    model_id = model.provider_model_id || model.id

    case mantle_wire(model) do
      :messages ->
        ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model, state)

      :responses ->
        ReqLLM.Providers.AmazonBedrock.Responses.decode_stream_event(event, model, state)

      :chat_completions ->
        openai = %{model | id: model_id, provider: :openai}
        {ReqLLM.Provider.Defaults.default_decode_stream_event(event, openai), state}
    end
  end

  def decode_stream_event(event, model, state) when is_map(event) do
    formatter = get_formatter_module(get_model_family(model.provider_model_id || model.id))
    decode_bound(event, model, formatter, state)
  end

  def decode_stream_event(_event, _model, state), do: {[], state}

  defp decode_bound(%{exception: _} = event, model, _formatter, state),
    do: decode_stream_event(event, model, state)

  defp decode_bound(%{data: _} = event, model, ReqLLM.Providers.AmazonBedrock.Anthropic, state),
    do: ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model, state)

  defp decode_bound(%{data: _} = event, model, _formatter, state) do
    openai = %{model | id: model.provider_model_id || model.id, provider: :openai}
    {ReqLLM.Provider.Defaults.default_decode_stream_event(event, openai), state}
  end

  defp decode_bound(event, model, formatter, state) when is_map(event) do
    {chunks, state} =
      cond do
        converse_event?(event) ->
          state = state || init_stream_state(model) || %{}

          {chunks, converse_state} =
            ReqLLM.Providers.AmazonBedrock.Converse.decode_stream_event(event, state[:converse])

          {chunks, Map.put(state, :converse, converse_state)}

        formatter == ReqLLM.Providers.AmazonBedrock.Anthropic ->
          ReqLLM.Providers.Anthropic.Response.decode_stream_event(%{data: event}, model, state)

        true ->
          {decode_formatter_stream_event(formatter, event), state}
      end

    {chunks ++ guardrail_stream_chunks(event), state}
  end

  defp decode_bound(_event, _model, _formatter, state), do: {[], state}

  defp guardrail_stream_chunks(%{"amazon-bedrock-guardrailAction" => action} = event) do
    meta = %{
      provider_meta: Map.take(event, ["amazon-bedrock-guardrailAction", "amazon-bedrock-trace"])
    }

    meta =
      if action == "INTERVENED", do: Map.put(meta, :finish_reason, :content_filter), else: meta

    [ReqLLM.StreamChunk.meta(meta)]
  end

  defp guardrail_stream_chunks(_event), do: []

  defp stream_exception_chunk(type, payload) do
    error =
      ReqLLM.Error.API.Request.exception(
        reason: payload["message"],
        response_body: payload,
        provider_code: type
      )

    ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: error, terminal?: true})
  end

  def flush_stream_state(model, %{formatter: _, state: state} = bound) do
    {chunks, state} = flush_stream_state(model, state)
    {chunks, %{bound | state: state}}
  end

  def flush_stream_state(model, state) do
    model_id = model.provider_model_id || model.id

    {chunks, state} =
      case get_model_family(model_id) do
        "anthropic" -> ReqLLM.Providers.Anthropic.Response.flush_stream_state(model, state)
        _ -> {[], state}
      end

    case state do
      %{converse: converse_state} ->
        {converse_chunks, converse_state} =
          ReqLLM.Providers.AmazonBedrock.Converse.flush_stream_state(converse_state)

        {chunks ++ converse_chunks, Map.put(state, :converse, converse_state)}

      _ ->
        {chunks, state}
    end
  end

  # Detect whether a streaming event is from the Converse API (camelCase keys)
  # vs InvokeModel/native API (which uses "type" field with snake_case values).
  @converse_event_keys ~w(contentBlockDelta contentBlockStart contentBlockStop messageStart messageStop metadata)
  defp converse_event?(event) when is_map(event) do
    Enum.any?(@converse_event_keys, &Map.has_key?(event, &1))
  end

  # Formatters may return a single chunk or a list — one wire event can decode
  # to content plus trailing metadata (annotations, reasoning details, logprobs).
  defp decode_formatter_stream_event(formatter, event) do
    case formatter.parse_stream_chunk(event, %{}) do
      {:ok, nil} -> []
      {:ok, chunks} when is_list(chunks) -> chunks
      {:ok, chunk} -> [chunk]
      {:error, _} -> []
    end
  end
end
