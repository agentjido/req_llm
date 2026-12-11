defmodule ReqLLM.Test.OpenAI.ResponsesAPIHelpers do
  @moduledoc """
  Shared request, response, and event builders for OpenAI Responses API unit tests.
  """

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @responses_url "https://api.openai.com/v1/responses"

  @spec phased_message_item(String.t(), String.t() | nil, String.t()) :: map()
  def phased_message_item(id, phase, text) do
    %{
      "id" => id,
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }
    |> then(fn item -> if phase, do: Map.put(item, "phase", phase), else: item end)
  end

  @spec refusal_message_item(String.t(), String.t()) :: map()
  def refusal_message_item(id, refusal) do
    %{
      "id" => id,
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "refusal", "refusal" => refusal}]
    }
  end

  @spec decode_stream_events([map()], LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def decode_stream_events(events, model) do
    {chunks, _state} =
      Enum.flat_map_reduce(events, nil, fn data, state ->
        ResponsesAPI.decode_stream_event(%{data: data}, model, state)
      end)

    chunks
  end

  @spec build_request(keyword()) :: Request.t()
  def build_request(opts \\ []) do
    context = Keyword.get(opts, :context, %ReqLLM.Context{messages: []})
    {model_id, model_struct} = extract_model(opts)
    provider_opts = normalize_provider_options(opts)

    req_opts =
      %{
        id: model_id,
        model: model_id,
        context: context,
        stream: Keyword.get(opts, :stream),
        max_output_tokens: Keyword.get(opts, :max_output_tokens),
        max_completion_tokens: Keyword.get(opts, :max_completion_tokens),
        max_tokens: Keyword.get(opts, :max_tokens),
        tools: Keyword.get(opts, :tools),
        tool_choice: Keyword.get(opts, :tool_choice),
        parallel_tool_calls: Keyword.get(opts, :parallel_tool_calls),
        reasoning_effort: Keyword.get(opts, :reasoning_effort),
        provider_options: provider_opts
      }
      |> maybe_put_opt(:operation, Keyword.get(opts, :operation))
      |> maybe_put_opt(:responses_transport, Keyword.get(opts, :responses_transport))
      |> maybe_put_opt(:req_llm_model, model_struct)

    private =
      %{context: context}
      |> maybe_put_model_private(model_struct)
      |> maybe_put_opt(:operation, Keyword.get(opts, :operation))

    Request.new(
      method: :post,
      url: @responses_url,
      headers: Keyword.get(opts, :headers, []),
      options: req_opts,
      private: private
    )
  end

  @spec build_body(keyword()) :: map()
  def build_body(opts \\ []) do
    context = Keyword.get(opts, :context, %ReqLLM.Context{messages: []})
    operation = Keyword.get(opts, :operation, :chat)
    {model_id, model_struct} = extract_model(opts)
    model = model_struct || resolve_openai_model(model_id)
    provider_opts = normalize_provider_options(opts)

    body_opts =
      opts
      |> Keyword.drop([:context, :id, :model, :req_llm_model, :operation, :reasoning_summary])
      |> Keyword.put(:provider_options, provider_opts)

    case ResponsesAPI.build_body(operation, model, context, body_opts) do
      {:ok, body} when is_map(body) -> body
      body when is_map(body) -> body
    end
  end

  @spec build_response(non_neg_integer(), term(), keyword()) :: {Request.t(), Response.t()}
  def build_response(status, body, opts \\ []) do
    context = Keyword.get(opts, :context, %ReqLLM.Context{messages: []})
    {model_id, model_struct} = extract_model(opts)

    req_opts =
      %{id: model_id, model: model_id, context: context}
      |> maybe_put_opt(:req_llm_model, model_struct)

    private =
      %{context: context}
      |> maybe_put_model_private(model_struct)

    req =
      Request.new(
        method: :post,
        url: @responses_url,
        headers: [],
        options: req_opts,
        private: private
      )

    resp =
      Response.new(
        status: status,
        headers: Keyword.get(opts, :headers, []),
        body: body
      )

    {req, resp}
  end

  @spec decode_response(non_neg_integer(), term(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, Exception.t()}
  def decode_response(status, body, opts \\ []) do
    {req, resp} = build_response(status, body, opts)
    ResponsesAPI.decode_response(req, resp)
  end

  defp extract_model(opts) do
    case Keyword.get(opts, :req_llm_model) || Keyword.get(opts, :model) do
      %LLMDB.Model{} = model -> {Keyword.get(opts, :id, model.id), model}
      id when is_binary(id) -> {Keyword.get(opts, :id, id), nil}
      _other -> {Keyword.get(opts, :id, "gpt-5"), nil}
    end
  end

  defp resolve_openai_model(model_id) do
    case ReqLLM.model("openai:#{model_id}") do
      {:ok, model} -> model
      {:error, _reason} -> LLMDB.Model.new!(%{provider: :openai, id: model_id})
    end
  end

  defp normalize_provider_options(opts) do
    provider_opts = Keyword.get(opts, :provider_options, [])

    case Keyword.get(opts, :reasoning_summary) do
      nil -> provider_opts
      summary -> Keyword.put(provider_opts, :reasoning_summary, summary)
    end
  end

  defp maybe_put_opt(map, _key, nil), do: map
  defp maybe_put_opt(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_model_private(private, nil), do: private

  defp maybe_put_model_private(private, %LLMDB.Model{} = model) do
    private
    |> Map.put(:model, model)
    |> Map.put(:req_llm_model, model)
  end
end
