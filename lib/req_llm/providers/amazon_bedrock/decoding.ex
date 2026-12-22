defmodule ReqLLM.Providers.AmazonBedrock.Decoding do
  @moduledoc false

  @dialyzer :no_match

  def guardrail_stream_chunks(%{"amazon-bedrock-guardrailAction" => action} = event) do
    meta = %{
      provider_meta: Map.take(event, ["amazon-bedrock-guardrailAction", "amazon-bedrock-trace"])
    }

    meta =
      if action == "INTERVENED", do: Map.put(meta, :finish_reason, :content_filter), else: meta

    [ReqLLM.StreamChunk.meta(meta)]
  end

  def guardrail_stream_chunks(_event), do: []

  def stream_exception_chunk(type, payload) do
    error =
      ReqLLM.Error.API.Request.exception(
        reason: payload["message"],
        response_body: payload,
        provider_code: type
      )

    ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: error, terminal?: true})
  end

  # Detect whether a streaming event is from the Converse API (camelCase keys)
  # vs InvokeModel/native API (which uses "type" field with snake_case values).
  @converse_event_keys ~w(contentBlockDelta contentBlockStart contentBlockStop messageStart messageStop metadata)
  def converse_event?(event) when is_map(event) do
    Enum.any?(@converse_event_keys, &Map.has_key?(event, &1))
  end

  # Formatters may return a single chunk or a list — one wire event can decode
  # to content plus trailing metadata (annotations, reasoning details, logprobs).
  def decode_formatter_stream_event(formatter, event) do
    case formatter.parse_stream_chunk(event, %{}) do
      {:ok, nil} -> []
      {:ok, chunks} when is_list(chunks) -> chunks
      {:ok, chunk} -> [chunk]
      {:error, _} -> []
    end
  end

  def apply_guardrail_action(response, %{"amazon-bedrock-guardrailAction" => "INTERVENED"}),
    do: %{response | finish_reason: :content_filter}

  def apply_guardrail_action(response, _body), do: response

  # A native request body is the declared model's; Bedrock validates it against
  # the model the profile serves and says only "schema violations" when they
  # differ. Converse bodies are model-agnostic, so a 400 there is something else.
  def error_reason(400, %{inference_profile_arn: arn, model: model_id, use_converse: false})
      when is_binary(arn) do
    "Bedrock API error (the body was built in #{model_id}'s native format and sent through #{arn}; " <>
      "a 400 here usually means the profile serves another model)"
  end

  def error_reason(_status, _options), do: "Bedrock API error"
end
