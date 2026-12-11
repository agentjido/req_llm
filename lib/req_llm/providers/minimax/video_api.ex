defmodule ReqLLM.Providers.Minimax.VideoAPI do
  @moduledoc """
  MiniMax Video API driver.

  Implements request/response handling for MiniMax video generation via the
  native async endpoints:

    * `POST /v2/video_generation` - create a generation task, returns `task_id`
    * `GET /v2/query/video_generation/{task_id}` - poll task status, returns
      the video download URL on success

  The request body uses the multimodal `content[]` shape (`text` /
  `image_url` / `video_url` / `audio_url` with optional `role`), which is
  encoded from the structured keyword list passed to `ReqLLM.Video`.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Providers.Minimax.VideoShared
  alias ReqLLM.Video.Task

  @status_map %{
    "queued" => :queued,
    "running" => :running,
    "succeeded" => :succeeded,
    "failed" => :failed,
    "cancelled" => :cancelled
  }

  @spec path() :: String.t()
  def path, do: "/v2/video_generation"

  @doc """
  Base URL for the MiniMax V2 video endpoints (the V1 base URL does not apply).
  """
  @spec base_url() :: String.t()
  def base_url, do: "https://api.minimax.io"

  @doc """
  Path of the task query endpoint for the given `task_id`.
  """
  @spec query_path(String.t()) :: String.t()
  def query_path(task_id) do
    "/v2/query/video_generation/#{task_id}"
  end

  @spec build_body(atom(), LLMDB.Model.t() | String.t(), term(), keyword() | map()) ::
          map() | nil
  def build_body(:video, model, content, opts) do
    opts_map = VideoShared.to_options_map(opts)

    %{
      "model" => VideoShared.model_id(model) || opts_map[:model],
      "content" => encode_content(content || opts_map[:content])
    }
    |> VideoShared.maybe_put_string("resolution", opts_map[:resolution])
    |> VideoShared.maybe_put_integer("duration", opts_map[:duration])
    |> VideoShared.maybe_put_string("ratio", opts_map[:ratio])
    |> VideoShared.maybe_put_string("callback_url", opts_map[:callback_url])
  end

  def build_body(:video_query, _model, _input, _opts), do: nil

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, Task.t()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    body = ensure_parsed_body(resp.body)

    case VideoShared.minimax_error?(body, check_type_error: true) do
      {:error, error} ->
        {:error, error}

      :ok ->
        case resp.status do
          200 ->
            case VideoShared.request_operation(req) do
              :video -> VideoShared.decode_create_response(req, resp, body)
              :video_query -> decode_query_response(req, resp, body)
            end

          status ->
            {:error,
             ReqLLM.Error.API.Response.exception(
               reason: "MiniMax Video API error",
               status: status,
               headers: HTTPResponse.take_headers(resp, ["retry-after"]),
               response_body: resp.body
             )}
        end
    end
  end

  defp decode_query_response(req, _resp, %{"task" => task}) when is_map(task) do
    status = task |> Map.get("status", "queued") |> VideoShared.decode_status(@status_map)

    task_struct = %Task{
      task_id: Map.get(task, "id", VideoShared.request_task_id(req)),
      status: status,
      url: get_in(task, ["content", "url"]),
      error: decode_error(get_in(task, ["error"])),
      model: Map.get(task, "model", VideoShared.request_model_id(req)),
      provider: :minimax,
      provider_meta: %{
        "minimax" =>
          Map.take(task, ["created_at", "updated_at", "resolution", "duration", "ratio"])
      }
    }

    {:ok, task_struct}
  end

  defp decode_query_response(_req, resp, body) do
    VideoShared.malformed_response(resp, body, "missing task in response")
  end

  defp decode_error(nil), do: nil

  defp decode_error(%{"message" => message} = error) do
    code = Map.get(error, "code")

    if code do
      "#{code}: #{message}"
    else
      message
    end
  end

  defp decode_error(_), do: nil

  defp encode_content(content) when is_list(content) do
    prompt = Keyword.get(content, :prompt)

    text_item = %{"type" => "text", "text" => prompt}

    image_items =
      encode_media_items(content, :first_frame_image, "image_url", "first_frame") ++
        encode_media_items(content, :last_frame_image, "image_url", "last_frame") ++
        encode_media_items(content, :reference_images, "image_url", "reference_image")

    video_items =
      encode_media_items(content, :reference_videos, "video_url", "reference_video")

    audio_items =
      encode_media_items(content, :reference_audio, "audio_url", "reference_audio")

    [text_item | image_items ++ video_items ++ audio_items]
  end

  defp encode_content(_content), do: []

  defp encode_media_items(content, key, type, role) do
    case Keyword.get(content, key) do
      nil ->
        []

      value when is_binary(value) ->
        [media_item(type, role, value)]

      values when is_list(values) ->
        Enum.map(values, &media_item(type, role, &1)) |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp media_item(type, role, url) when is_binary(url) do
    %{"type" => type, type => %{"url" => url}, "role" => role}
  end

  defp media_item(_type, _role, _url), do: nil
end
