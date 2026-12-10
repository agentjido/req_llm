defmodule ReqLLM.Providers.Azure.StreamDecoder do
  @moduledoc false

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [call_formatter: 3, effective_model_id: 1, get_formatter: 2]

  def init_stream_state(model) do
    model_id = effective_model_id(model)
    formatter = get_formatter(model_id, model)

    if function_exported?(formatter, :init_stream_state, 0) do
      call_formatter(formatter, :init_stream_state, [])
    end
  end

  def decode_stream_event(event, model) do
    {chunks, _state} = decode_stream_event(event, model, nil)
    chunks
  end

  def decode_stream_event(event, model, state) do
    model_id = effective_model_id(model)

    if ReqLLM.Images.OpenAICompatible.gpt_image_model?(model_id) do
      {ReqLLM.Images.OpenAICompatible.decode_stream_event(event, model), state}
    else
      decode_formatter_stream_event(event, model, model_id, state)
    end
  end

  defp decode_formatter_stream_event(event, model, model_id, state) do
    formatter = get_formatter(model_id, model)

    cond do
      function_exported?(formatter, :decode_stream_event, 3) ->
        call_formatter(formatter, :decode_stream_event, [event, model, state])

      function_exported?(formatter, :decode_stream_event, 2) ->
        chunks = call_formatter(formatter, :decode_stream_event, [event, model])
        {chunks, state}

      true ->
        {[], state}
    end
  end

  def flush_stream_state(model, state) do
    model_id = effective_model_id(model)
    formatter = get_formatter(model_id, model)

    if function_exported?(formatter, :flush_stream_state, 1) do
      call_formatter(formatter, :flush_stream_state, [state])
    else
      {[], state}
    end
  end
end
