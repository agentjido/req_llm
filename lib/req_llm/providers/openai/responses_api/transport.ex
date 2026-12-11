defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.Transport do
  @moduledoc false

  import ReqLLM.Providers.OpenAI.ResponsesAPI.RequestEncoder, only: [build_request_body: 4]

  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.OpenAI

  @spec attach_websocket_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, map()} | {:error, Exception.t()}
  def attach_websocket_stream(model, context, opts) do
    headers = OpenAI.WebSocket.headers(model, opts)
    url = OpenAI.WebSocket.responses_url(model, opts)
    model_id = model.provider_model_id || model.id

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, nil)
      |> Keyword.put(:responses_transport, :websocket)
      |> Keyword.put(:model, model_id)
      |> Keyword.put(:context, context)
      |> Keyword.put(:base_url, Options.effective_base_url(OpenAI, model, opts))
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model_id, cleaned_opts, nil)
    create_event = Map.put(body, "type", "response.create")

    {:ok,
     %{
       url: url,
       headers: headers,
       initial_messages: [Jason.encode!(create_event)],
       http_context: OpenAI.WebSocket.http_context(url, headers),
       canonical_json: body,
       fallback_transport: :http
     }}
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Responses API websocket request: #{Exception.message(error)}"
       )}
  end
end
