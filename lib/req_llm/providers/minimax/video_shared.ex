defmodule ReqLLM.Providers.Minimax.VideoShared do
  @moduledoc false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Video.Task

  @spec decode_create_response(Request.t(), ReqLLM.HTTP.Response.t(), term()) ::
          {:ok, Task.t()} | {:error, Exception.t()}
  def decode_create_response(req, _resp, %{"task_id" => task_id} = body) do
    task = %Task{
      task_id: task_id,
      status: :queued,
      model: request_model_id(req),
      provider: :minimax,
      provider_meta: %{"minimax" => Map.delete(body, "task_id")}
    }

    {:ok, task}
  end

  def decode_create_response(_req, resp, body) do
    malformed_response(resp, body, "missing task_id in response")
  end

  @spec decode_status(term(), map()) :: atom()
  def decode_status(status, status_map) when is_binary(status) do
    Map.get(status_map, status, :queued)
  end

  def decode_status(_status, _status_map), do: :queued

  @spec minimax_error?(term(), keyword()) :: :ok | {:error, Exception.t()}
  def minimax_error?(body, opts \\ [])

  def minimax_error?(body, opts) when is_map(body) do
    case get_in(body, ["base_resp", "status_code"]) do
      code when is_integer(code) and code != 0 ->
        status_msg =
          get_in(body, ["base_resp", "status_msg"]) || "MiniMax video generation failed"

        {:error,
         ReqLLM.Error.API.Response.exception(
           reason: "MiniMax error #{code}: #{status_msg}",
           status: code,
           response_body: body
         )}

      _ ->
        if Keyword.get(opts, :check_type_error, false) and Map.get(body, "type") == "error" do
          message = get_in(body, ["error", "message"]) || "MiniMax video generation failed"

          {:error,
           ReqLLM.Error.API.Response.exception(
             reason: "MiniMax error: #{message}",
             status: 400,
             response_body: body
           )}
        else
          :ok
        end
    end
  end

  def minimax_error?(_body, _opts), do: :ok

  @spec malformed_response(ReqLLM.HTTP.Response.t(), term(), String.t()) ::
          {:error, Exception.t()}
  def malformed_response(resp, body, detail) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "MiniMax Video API error: #{detail}",
       status: resp.status,
       response_body: body
     )}
  end

  @spec maybe_put_string(map(), String.t(), term()) :: map()
  def maybe_put_string(body, _key, nil), do: body

  def maybe_put_string(body, key, value) when is_atom(value) do
    Map.put(body, key, Atom.to_string(value))
  end

  def maybe_put_string(body, key, value) when is_binary(value), do: Map.put(body, key, value)
  def maybe_put_string(body, _key, _value), do: body

  @spec maybe_put_integer(map(), String.t(), term()) :: map()
  def maybe_put_integer(body, _key, nil), do: body
  def maybe_put_integer(body, key, value) when is_integer(value), do: Map.put(body, key, value)
  def maybe_put_integer(body, _key, _value), do: body

  @spec maybe_put_boolean(map(), String.t(), term()) :: map()
  def maybe_put_boolean(body, _key, nil), do: body
  def maybe_put_boolean(body, key, value) when is_boolean(value), do: Map.put(body, key, value)
  def maybe_put_boolean(body, _key, _value), do: body

  @spec request_operation(Request.t()) :: atom() | nil
  def request_operation(req) do
    Request.get_private(req, :operation) || Request.get_option(req, :operation)
  end

  @spec request_model_id(Request.t()) :: String.t() | nil
  def request_model_id(req) do
    model_id(Request.get_private(req, :model) || Request.get_private(req, :req_llm_model)) ||
      Request.get_option(req, :model)
  end

  @spec request_task_id(Request.t()) :: String.t() | nil
  def request_task_id(req) do
    Request.get_private(req, :task_id) || Request.get_option(req, :task_id)
  end

  @spec model_id(term()) :: String.t() | nil
  def model_id(%LLMDB.Model{} = model), do: model.provider_model_id || model.id
  def model_id(id) when is_binary(id), do: id
  def model_id(_other), do: nil

  @spec to_options_map(term()) :: map()
  def to_options_map(opts) when is_map(opts), do: opts
  def to_options_map(opts) when is_list(opts), do: Map.new(opts)
  def to_options_map(_other), do: %{}
end
