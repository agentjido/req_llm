defmodule ReqLLM.Providers.Loopling do
  @moduledoc """
  loopling provider for video generation.

  [loopling](https://loopling.ai/developers) serves video models from several makers through
  one API. This provider covers `ReqLLM.generate_video/3`, `query_video/3`, `wait_video/3` and
  `upload_video_file/3`. Other operations return a parameter error.

  `GET https://loopling.ai/v1/models` lists the model IDs with their resolutions, durations and
  inputs, and needs no key.

  ## Configuration

      LOOPLING_API_KEY=your-loopling-api-key

  Create a key at https://loopling.ai/developers/keys. The key is only sent to
  `https://loopling.ai/v1`. The provider rejects other base URLs and HTTP destination
  overrides. It does not follow redirects.

  ## Examples

      {:ok, task} =
        ReqLLM.generate_video("loopling:seedance-2.5", [prompt: "A paper boat on a pond"],
          duration: 5,
          resolution: "720p",
          ratio: "16:9"
        )

      {:ok, %{status: :succeeded, url: url}} =
        ReqLLM.wait_video("loopling:seedance-2.5", task.task_id)

      # Image to video. A local file is uploaded first.
      ReqLLM.generate_video("loopling:seedance-2.5",
        [prompt: "The boat drifts away", first_frame_image: {:file, "boat.png"}],
        duration: 5
      )

  The video URL needs no key and works for 7 days. `query_video/3` returns a fresh one.
  `provider_meta["loopling"]` can hold `progress` (0 to 100) while the task runs. Once the task
  ends it holds `usd_payg_charged`, the charge in dollars.

  ## Submitting once

  Every create request carries an `Idempotency-Key`, so an automatic retry returns the first
  task instead of starting another. If the outcome stays unknown, the error message names the
  key. Send the same request with it to get the task without a second charge:

      ReqLLM.generate_video(model, content,
        duration: 5,
        provider_options: [idempotency_key: "the-key-from-the-error"]
      )

  Choose the key yourself, one per video, if you use `:total_timeout` or need to repeat a
  request after a restart.

  Requests carry `metadata: {"client": "req_llm"}`, which tells loopling the integration they
  came from. It holds nothing about you or your users.
  """

  use ReqLLM.Provider,
    id: :loopling,
    default_base_url: "https://loopling.ai/v1",
    default_env_key: "LOOPLING_API_KEY"

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1, maybe_put: 3]

  alias ReqLLM.Error.API
  alias ReqLLM.Error.Invalid
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Options
  alias ReqLLM.Step.Retry
  alias ReqLLM.Video

  @provider_schema [
    generate_audio: [
      type: :boolean,
      doc: "Generate a synchronised audio track. The API default is true."
    ],
    idempotency_key: [
      type: :string,
      doc: "Key that identifies this video. A repeated request with it returns the first task."
    ]
  ]

  @supported_operations [:video, :video_query, :video_upload]
  @request_options [:operation, :content, :duration, :resolution, :ratio, :callback_url] ++
                     Keyword.keys(@provider_schema)
  @max_message_length 500

  @statuses %{
    "queued" => :queued,
    "running" => :running,
    "succeeded" => :succeeded,
    "failed" => :failed,
    "cancelled" => :cancelled,
    "canceled" => :cancelled
  }

  @impl ReqLLM.Provider
  def prepare_request(:video, model_spec, content, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_base_url(model, opts),
         {:ok, opts} <- Options.process(__MODULE__, :video, model, opts) do
      key = opts[:idempotency_key] || ReqLLM.ID.uuid7()
      timeout = opts[:receive_timeout] || video_receive_timeout()

      request =
        [method: :post, url: "/video/generations", compressed: false]
        |> new_request(:video, model, timeout, opts)
        |> Req.Request.merge_options([content: content] ++ Keyword.take(opts, @request_options))
        |> Req.Request.put_header("idempotency-key", key)
        |> Req.Request.merge_options(retry: &retry_submission/2)
        |> Req.Request.append_error_steps(loopling_unknown_outcome: &name_idempotency_key/1)

      {:ok, request}
    end
  end

  def prepare_request(:video_query, model_spec, task_id, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_base_url(model, opts) do
      path = "/video/generations/" <> URI.encode(task_id, &URI.char_unreserved?/1)
      timeout = opts[:receive_timeout] || 30_000

      {:ok, new_request([method: :get, url: path], :video_query, model, timeout, opts)}
    end
  end

  def prepare_request(:video_upload, model_spec, file_binary, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_base_url(model, opts) do
      file =
        {file_binary,
         filename: opts[:filename] || "input",
         content_type: opts[:media_type] || "application/octet-stream"}

      timeout = opts[:receive_timeout] || video_receive_timeout()
      request = [method: :post, url: "/files", form_multipart: [file: file]]

      {:ok, new_request(request, :video_upload, model, timeout, opts)}
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end

  @impl ReqLLM.Provider
  def encode_body(%Req.Request{options: %{operation: :video} = options} = request) do
    content = options[:content]

    body =
      %{model: options[:model], metadata: %{client: "req_llm"}}
      |> maybe_put(:prompt, content[:prompt])
      |> maybe_put(:first_frame_url, content[:first_frame_image])
      |> maybe_put(:last_frame_url, content[:last_frame_image])
      |> maybe_put(:reference_image_urls, media_list(content[:reference_images]))
      |> maybe_put(:reference_video_urls, media_list(content[:reference_videos]))
      |> maybe_put(:reference_audio_urls, media_list(content[:reference_audio]))
      |> maybe_put(:duration, options[:duration])
      |> maybe_put(:resolution, options[:resolution])
      |> maybe_put(:aspect_ratio, options[:ratio])
      |> maybe_put(:generate_audio, options[:generate_audio])
      |> maybe_put(:webhook_url, options[:callback_url])

    put_in(request.options[:json], body)
  end

  def encode_body(request), do: request

  @impl ReqLLM.Provider
  def decode_response({request, %Req.Response{status: status} = response}) do
    case {status, request.options[:operation], ensure_parsed_body(response.body)} do
      {status, :video_upload, %{"id" => id} = body} when status in 200..299 ->
        {request, %{response | body: decode_file(id, body)}}

      {status, _operation, %{"id" => id, "status" => _} = body} when status in 200..299 ->
        {request, %{response | body: decode_task(id, body)}}

      {_status, _operation, body} ->
        {request, response_error(response, body)}
    end
  end

  defp new_request(req_options, operation, model, timeout, opts) do
    http_options =
      (opts[:req_http_options] || [])
      |> Enum.to_list()
      |> Defaults.merge_finch_options(pool_timeout: timeout)

    ([receive_timeout: timeout] ++ http_options)
    |> Keyword.merge(req_options)
    |> Req.new()
    |> Req.Request.register_options(
      @request_options ++ [:base_url, :req_http_options, :purpose, :filename, :media_type]
    )
    |> attach(model, opts)
    |> Req.Request.delete_option(:follow_redirects)
    |> Req.Request.merge_options(
      operation: operation,
      base_url: default_base_url(),
      redirect: false
    )
  end

  defp video_receive_timeout, do: Application.get_env(:req_llm, :video_receive_timeout, 60_000)

  defp validate_base_url(model, opts) do
    base_url = Options.effective_base_url(__MODULE__, model, opts)

    cond do
      String.trim_trailing(base_url, "/") != default_base_url() ->
        {:error,
         Invalid.Parameter.exception(
           parameter: "base_url: loopling keys are only sent to #{default_base_url()}"
         )}

      Enum.any?(opts[:req_http_options] || [], fn {key, _} -> key in [:url, :base_url] end) ->
        {:error,
         Invalid.Parameter.exception(
           parameter: "req_http_options: loopling does not accept :url or :base_url"
         )}

      true ->
        :ok
    end
  end

  defp media_list(nil), do: nil
  defp media_list(media), do: List.wrap(media)

  # Repeating a create request returns the first task, except after a 502 or 503
  # from the API itself: the key then belongs to a task that has already failed.
  # Req asks again about the error decoded from a response; that answer is final.
  defp retry_submission(request, %Req.Response{status: status} = response)
       when status in [502, 503] do
    case ensure_parsed_body(response.body) do
      %{"error" => %{"type" => _, "message" => _}} -> false
      _ -> Retry.should_retry?(request, response)
    end
  end

  defp retry_submission(_request, %API.Request{}), do: false

  defp retry_submission(request, response_or_exception),
    do: Retry.should_retry?(request, response_or_exception)

  defp name_idempotency_key({request, %API.Request{} = error}) do
    if unknown_outcome?(error) do
      [key] = Req.Request.get_header(request, "idempotency-key")

      note =
        "The task may exist. Send the same request with " <>
          "provider_options: [idempotency_key: #{inspect(key)}] to get it without a second charge."

      {request, %{error | reason: "#{error.reason}. #{note}"}}
    else
      {request, error}
    end
  end

  defp unknown_outcome?(%API.Request{cause: %Req.TransportError{reason: reason}}),
    do: reason not in [:econnrefused, :nxdomain]

  defp unknown_outcome?(%API.Request{status: status, provider_code: code}),
    do: status in [409, 500] or is_nil(code)

  defp decode_file(id, body) do
    %Video.File{
      file_id: id,
      filename: body["filename"],
      bytes: body["bytes"],
      provider_meta: %{
        "loopling" => Map.take(body, ["kind", "content_type", "created_at", "expires_at"])
      }
    }
  end

  defp decode_task(id, body) do
    %Video.Task{
      task_id: id,
      status: Map.get(@statuses, body["status"], :queued),
      url: get_in(body, ["video", "url"]),
      error: task_error(body["error"]),
      deadline_at: parse_time(body["deadline_at"]),
      model: body["model"],
      provider: :loopling,
      provider_meta: %{"loopling" => task_meta(body)}
    }
  end

  defp task_meta(body) do
    body
    |> Map.take(
      ~w(created_at completed_at progress estimated_seconds seed usd_payg_reserved usd_payg_charged result_expired)
    )
    |> Map.merge(
      Map.take(body["video"] || %{}, ~w(expires_at duration_seconds resolution aspect_ratio))
    )
  end

  defp parse_time(time) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp parse_time(_time), do: nil

  defp task_error(%{"code" => code, "message" => message}), do: "#{code}: #{cap(message)}"
  defp task_error(_error), do: nil

  defp response_error(response, %{"error" => %{"type" => type, "message" => message} = error}) do
    API.Request.exception(
      reason: cap(message),
      status: response.status,
      provider_code: error["code"] || type,
      retryable: error["retryable"],
      response_body: %{"error" => error},
      headers: Map.take(response.headers, ["retry-after"])
    )
  end

  defp response_error(response, body) do
    API.Request.exception(
      reason: "Unexpected response from the loopling API",
      status: response.status,
      response_body: body
    )
  end

  defp cap(message), do: message |> to_string() |> String.slice(0, @max_message_length)
end
