defmodule ReqLLM.Providers.Minimax.VideoAPIV1 do
  @moduledoc """
  MiniMax Video API V1 driver (Hailuo series).

  Implements request/response handling for the legacy MiniMax video generation
  endpoints used by the `MiniMax-Hailuo-*`, `I2V-01*`, and `T2V-01*` models:

    * `POST /v1/video_generation` - create a generation task, returns `task_id`
    * `GET /v1/query/video_generation?task_id=...` - poll task status, returns
      a `file_id` on success
    * `GET /v1/files/retrieve?file_id=...` - resolve the `file_id` to a
      time-limited download URL

  Unlike the V2 API (MiniMax-H3), the request body is flat (`prompt`,
  `first_frame_image`, ...) and the query endpoint takes `task_id` as a query
  parameter. Task statuses are `Preparing` / `Queueing` / `Processing` /
  `Success` / `Fail`.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Providers.Minimax.VideoShared
  alias ReqLLM.Video.Task

  @status_map %{
    "Preparing" => :queued,
    "Queueing" => :queued,
    "Processing" => :running,
    "Success" => :succeeded,
    "Fail" => :failed
  }

  @spec path() :: String.t()
  def path, do: "/video_generation"

  @doc """
  Path of the task query endpoint for the given `task_id`.
  """
  @spec query_path(String.t()) :: String.t()
  def query_path(task_id) do
    "/query/video_generation?task_id=#{task_id}"
  end

  @doc """
  Path of the file retrieval endpoint for the given `file_id`.
  """
  @spec retrieve_path(String.t()) :: String.t()
  def retrieve_path(file_id) do
    "/files/retrieve?file_id=#{file_id}"
  end

  @doc """
  Path of the file upload endpoint.
  """
  @spec upload_path() :: String.t()
  def upload_path, do: "/files/upload"

  @doc """
  Base URL for the MiniMax V1 video endpoints.
  """
  @spec base_url() :: String.t()
  def base_url, do: "https://api.minimax.io/v1"

  @spec build_body(atom(), LLMDB.Model.t() | String.t(), term(), keyword() | map()) ::
          map() | nil
  def build_body(:video, model, content, opts) do
    opts_map = VideoShared.to_options_map(opts)
    provider_opts = provider_options(opts_map)
    content = content || opts_map[:content] || []

    %{"model" => VideoShared.model_id(model) || opts_map[:model]}
    |> VideoShared.maybe_put_string("prompt", Keyword.get(content, :prompt))
    |> VideoShared.maybe_put_string("first_frame_image", Keyword.get(content, :first_frame_image))
    |> VideoShared.maybe_put_string("last_frame_image", Keyword.get(content, :last_frame_image))
    |> VideoShared.maybe_put_boolean(
      "prompt_optimizer",
      option_lookup(opts_map, provider_opts, :prompt_optimizer)
    )
    |> VideoShared.maybe_put_boolean(
      "fast_pretreatment",
      option_lookup(opts_map, provider_opts, :fast_pretreatment)
    )
    |> VideoShared.maybe_put_integer("duration", opts_map[:duration])
    |> VideoShared.maybe_put_string("resolution", opts_map[:resolution])
    |> VideoShared.maybe_put_string("callback_url", opts_map[:callback_url])
  end

  def build_body(operation, _model, _input, _opts)
      when operation in [:video_query, :video_retrieve, :video_upload] do
    nil
  end

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, Task.t() | ReqLLM.Video.File.t()} | {:error, Exception.t()}
  def decode_response(%Request{}, %HTTPResponse{status: status} = resp)
      when status not in 200..299 do
    body = ensure_parsed_body(resp.body)

    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: http_error_reason(body),
       status: status,
       headers: HTTPResponse.take_headers(resp, ["retry-after"]),
       response_body: body
     )}
  end

  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    body = ensure_parsed_body(resp.body)

    case VideoShared.request_operation(req) do
      :video ->
        with :ok <- VideoShared.minimax_error?(body) do
          VideoShared.decode_create_response(req, resp, body)
        end

      :video_query ->
        decode_query_response(req, resp, body)

      :video_retrieve ->
        with :ok <- VideoShared.minimax_error?(body) do
          decode_retrieve_response(req, resp, body)
        end

      :video_upload ->
        with :ok <- VideoShared.minimax_error?(body) do
          decode_upload_response(req, resp, body)
        end
    end
  end

  defp decode_query_response(req, _resp, %{"status" => status} = body)
       when is_binary(status) do
    case get_in(body, ["base_resp", "status_code"]) do
      code when is_integer(code) and code != 0 and status != "Fail" ->
        status_msg =
          get_in(body, ["base_resp", "status_msg"]) || "MiniMax video query failed"

        {:error,
         ReqLLM.Error.API.Response.exception(
           reason: "MiniMax error #{code}: #{status_msg}",
           status: code,
           response_body: body
         )}

      _ ->
        task = %Task{
          task_id: Map.get(body, "task_id", VideoShared.request_task_id(req)),
          status: VideoShared.decode_status(Map.get(body, "status"), @status_map),
          file_id: Map.get(body, "file_id"),
          error: decode_error(body),
          model: VideoShared.request_model_id(req),
          provider: :minimax,
          provider_meta: %{
            "minimax" => Map.take(body, ["video_width", "video_height", "base_resp"])
          }
        }

        {:ok, task}
    end
  end

  defp decode_query_response(_req, resp, body) do
    VideoShared.malformed_response(resp, body, "missing status in query response")
  end

  defp decode_upload_response(
         _req,
         _resp,
         %{"file" => %{"file_id" => file_id} = file_body} = body
       )
       when is_binary(file_id) or is_integer(file_id) do
    file = %ReqLLM.Video.File{
      file_id: file_id,
      filename: Map.get(file_body, "filename"),
      bytes: Map.get(file_body, "bytes"),
      purpose: Map.get(file_body, "purpose"),
      provider_meta: %{"minimax" => Map.take(body, ["base_resp"])}
    }

    {:ok, file}
  end

  defp decode_upload_response(_req, resp, body) do
    VideoShared.malformed_response(resp, body, "missing file_id in upload response")
  end

  defp decode_retrieve_response(
         _req,
         _resp,
         %{
           "file" => %{"file_id" => file_id, "download_url" => download_url} = file_body
         } = body
       )
       when (is_binary(file_id) or is_integer(file_id)) and is_binary(download_url) and
              download_url != "" do
    file = %ReqLLM.Video.File{
      file_id: file_id,
      url: download_url,
      filename: Map.get(file_body, "filename"),
      bytes: Map.get(file_body, "bytes"),
      purpose: Map.get(file_body, "purpose"),
      provider_meta: %{"minimax" => Map.take(body, ["base_resp"])}
    }

    {:ok, file}
  end

  defp decode_retrieve_response(_req, resp, body) do
    VideoShared.malformed_response(
      resp,
      body,
      "missing file_id or download_url in retrieve response"
    )
  end

  defp decode_error(%{"status" => "Fail"} = body) do
    get_in(body, ["base_resp", "status_msg"]) || "MiniMax video generation failed"
  end

  defp decode_error(_body), do: nil

  defp http_error_reason(body) do
    case get_in(body, ["base_resp", "status_code"]) do
      code when is_integer(code) and code != 0 ->
        status_msg = get_in(body, ["base_resp", "status_msg"]) || "request failed"
        "MiniMax error #{code}: #{status_msg}"

      _ ->
        "MiniMax Video API error"
    end
  end

  defp provider_options(opts_map) do
    case Map.get(opts_map, :provider_options, []) do
      list when is_list(list) -> list
      map when is_map(map) -> map
      _other -> []
    end
  end

  defp option_lookup(opts_map, provider_opts, key) do
    case Map.fetch(opts_map, key) do
      {:ok, value} when not is_nil(value) -> value
      _other -> provider_opt_get(provider_opts, key)
    end
  end

  defp provider_opt_get(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp provider_opt_get(opts, key) when is_map(opts), do: Map.get(opts, key)
  defp provider_opt_get(_opts, _key), do: nil
end
