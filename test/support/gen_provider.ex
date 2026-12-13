defmodule ReqLLM.Test.GenProvider do
  @moduledoc false
  @behaviour ReqLLM.Provider

  alias ReqLLM.{Context, HTTP, Response, StreamChunk}

  def provider_id, do: :gen_test

  def prepare_request(_, %{id: "no-key"}, _, _),
    do: {:error, ArgumentError.exception("API key missing")}

  def prepare_request(_, %{id: "missing"}, _, _), do: {:error, :not_found}
  def prepare_request(_, %{id: "unavailable"}, _, _), do: {:error, :unavailable}

  def prepare_request(operation, model, context, opts) do
    %Context{messages: [%{role: :user, content: [%{text: prompt}]}]} = context
    reply = "#{model.id}/#{opts[:max_tokens]}: #{prompt}"

    body = %Response{
      id: "offline",
      usage: %{input_tokens: 9, output_tokens: 4, reasoning_tokens: 2},
      model: model.id,
      message: Context.assistant(reply),
      context: context,
      object: if(operation == :object, do: %{"name" => prompt}),
      finish_reason: :stop
    }

    adapter = fn _ -> {:ok, HTTP.Response.new(status: 200, body: body)} end
    {:ok, HTTP.Request.new(url: "https://offline.invalid", options: %{adapter: adapter})}
  end

  def stream_transport(_model, _opts), do: :in_process

  def attach_in_process_stream(%{id: "json"}, _context, _opts) do
    chunks = [
      StreamChunk.text(~s({"name":)),
      StreamChunk.text(~s("Ada"})),
      StreamChunk.meta(%{finish_reason: :stop})
    ]

    {:ok, %ReqLLM.Provider.InProcessStream{stream: chunks}}
  end

  def attach_in_process_stream(_model, _context, _opts) do
    chunks = [
      StreamChunk.thinking("hidden"),
      StreamChunk.text("first "),
      StreamChunk.text("second"),
      StreamChunk.meta(%{finish_reason: :stop})
    ]

    {:ok, %ReqLLM.Provider.InProcessStream{stream: chunks}}
  end

  def decode_response(_request, response), do: {:ok, response.body}
end
