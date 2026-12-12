defmodule ReqLLM.Test.GenProvider do
  @moduledoc false
  @behaviour ReqLLM.Provider

  alias ReqLLM.{Context, HTTP, Response, StreamChunk}

  def provider_id, do: :gen_test

  def prepare_request(operation, model, context, opts) do
    %Context{messages: [%{role: :user, content: [%{text: prompt}]}]} = context
    reply = "#{model.id}/#{opts[:max_tokens]}: #{prompt}"

    body = %Response{
      id: "offline",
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

Application.put_env(:req_llm, :load_dotenv, false)
Application.put_env(:req_llm, :default_model, "gen_test:default")
Application.put_env(:req_llm, :warn_unverified_models, false)
Application.put_env(:llm_db, :skip_packaged_load, true)
{:ok, _} = Application.ensure_all_started(:req_llm)
:gen_test = ReqLLM.Providers.register!(ReqLLM.Test.GenProvider)
Mix.Tasks.ReqLlm.Gen.run(System.argv())
