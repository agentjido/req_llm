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

    base_url = Options.effective_base_url(OpenAI, model, opts)

    cleaned_opts =
      opts
      |> OpenAI.WebSocket.response_options(model_id, context, base_url)
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model_id, cleaned_opts, nil)
    OpenAI.WebSocket.response_stream(url, headers, body)
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Responses API websocket request: #{Exception.message(error)}"
       )}
  end
end
