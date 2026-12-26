defmodule ReqLLM.Providers.TrustedRouter.Media do
  @moduledoc false

  alias ReqLLM.{Context, Message, Response}
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Message.ContentPart

  @statuses %{
    "pending" => :queued,
    "in_progress" => :running,
    "completed" => :succeeded,
    "failed" => :failed
  }

  @spec encode(:image | :video, term(), keyword(), keyword()) ::
          {:ok, String.t(), map(), Context.t() | nil} | {:error, term()}
  def encode(:image, input, opts, original) do
    with :ok <- validate_image(opts),
         {:ok, context, prompt} <- ReqLLM.Images.OpenAICompatible.image_context(input, opts) do
      body =
        opts
        |> Map.new()
        |> Map.take([
          :provider,
          :resolution,
          :input_references,
          :n,
          :size,
          :aspect_ratio,
          :quality
        ])

      body =
        case body[:size] do
          {width, height} -> %{body | size: "#{width}x#{height}"}
          _ -> body
        end

      body =
        if original[:output_format],
          do: Map.put(body, :output_format, opts[:output_format]),
          else: body

      {:ok, "/images", Map.put(body, :prompt, prompt), context}
    end
  end

  def encode(:video, content, opts, _original) do
    frames =
      for {key, type} <- [first_frame_image: "first_frame", last_frame_image: "last_frame"],
          url = content[key],
          do: %{frame_type: type, image_url: url}

    references =
      for {key, type} <- [
            reference_images: "image",
            reference_audio: "audio",
            reference_videos: "video"
          ],
          url <- List.wrap(content[key]),
          do: %{type: type, url: url}

    cond do
      opts[:callback_url] ->
        {:error,
         Parameter.exception(parameter: "TrustedRouter video requires polling, not callbacks")}

      not is_binary(content[:prompt]) or String.trim(content[:prompt]) == "" ->
        {:error, Parameter.exception(parameter: "TrustedRouter video requires a prompt")}

      frames != [] and references != [] ->
        {:error, Parameter.exception(parameter: "Use either frame images or video references")}

      true ->
        body = opts |> Map.new() |> Map.take([:duration, :resolution, :provider, :generate_audio])

        fields = [
          prompt: content[:prompt],
          aspect_ratio: opts[:ratio],
          seed: opts[:video_seed],
          frame_images: frames,
          input_references: references
        ]

        {:ok, "/videos",
         Map.merge(body, Map.new(Enum.reject(fields, fn {_, v} -> v in [nil, []] end))), nil}
    end
  end

  defp validate_image(opts) do
    cond do
      opts[:source_image] || opts[:mask] ->
        {:error,
         Parameter.exception(parameter: "TrustedRouter does not support multipart image edits")}

      opts[:response_format] == :url ->
        {:error, Parameter.exception(parameter: "TrustedRouter returns image bytes, not URLs")}

      true ->
        :ok
    end
  end

  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)

  @spec decode(Req.Request.t(), Req.Response.t(), term()) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def decode(%{options: %{operation: :image}} = req, resp, %{"data" => [_ | _] = data} = body) do
    parts =
      for %{"b64_json" => encoded, "media_type" => "image/" <> _ = mime} <- data,
          is_binary(encoded),
          encoded != "",
          {:ok, bytes} <- [Base.decode64(encoded)],
          do: ContentPart.image(bytes, mime)

    if length(parts) == length(data) do
      usage = ReqLLM.Usage.normalize(body["usage"] || %{})

      result = %Response{
        id: body["id"] || "image-#{System.unique_integer([:positive])}",
        model: req.options.model,
        context: req.options.context,
        message: %Message{role: :assistant, content: parts},
        usage: Map.put(usage, :image_usage, ReqLLM.Usage.Image.build_generated(length(parts))),
        finish_reason: :stop,
        provider_meta: Map.delete(body, "data")
      }

      {req, %{resp | body: Context.merge_response(result.context, result)}}
    else
      invalid_response(req, resp)
    end
  end

  def decode(%{options: %{operation: op}} = req, resp, %{"id" => id, "status" => status} = body)
      when op in [:video, :video_query] and is_map_key(@statuses, status) do
    if valid_id?(id) do
      path = "/v1/videos/#{id}/content"

      url =
        if status == "completed" and match?([^path | _], body["unsigned_urls"]) do
          URI.merge(req.url, path) |> URI.to_string()
        end

      task = %ReqLLM.Video.Task{
        task_id: id,
        status: @statuses[status],
        url: url,
        error: body["error"],
        model: req.options.model,
        provider: :trustedrouter,
        provider_meta: body
      }

      {req, %{resp | body: task}}
    else
      invalid_response(req, resp)
    end
  end

  def decode(req, resp, _body), do: invalid_response(req, resp)

  defp invalid_response(req, resp) do
    {req,
     ReqLLM.Error.API.Response.exception(
       reason: "Invalid TrustedRouter media response",
       status: resp.status,
       response_body: resp.body
     )}
  end
end
