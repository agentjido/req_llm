defmodule ReqLLM.Providers.Minimax.VideoShared do
  @moduledoc false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Minimax.Shared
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
    with :ok <- Shared.status_error(body, "MiniMax video generation failed") do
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
  defdelegate maybe_put_string(body, key, value), to: ReqLLM.Provider.Media
  @spec maybe_put_integer(map(), String.t(), term()) :: map()
  defdelegate maybe_put_integer(body, key, value), to: ReqLLM.Provider.Media
  @spec maybe_put_boolean(map(), String.t(), term()) :: map()
  defdelegate maybe_put_boolean(body, key, value), to: ReqLLM.Provider.Media

  @spec request_operation(Request.t()) :: atom() | nil
  def request_operation(req) do
    Request.get_private(req, :operation) || Request.get_option(req, :operation)
  end

  @spec request_model_id(Request.t()) :: String.t() | nil
  defdelegate request_model_id(req), to: ReqLLM.Provider.Media

  @spec request_task_id(Request.t()) :: String.t() | nil
  def request_task_id(req) do
    Request.get_private(req, :task_id) || Request.get_option(req, :task_id)
  end

  @spec model_id(term()) :: String.t() | nil
  defdelegate model_id(model), to: ReqLLM.Provider.Media
  @spec to_options_map(term()) :: map()
  defdelegate to_options_map(opts), to: ReqLLM.Provider.Media
end
