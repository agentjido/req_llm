defmodule ReqLLM.Providers.TypeSafe do
  @moduledoc """
  TypeSafe evaluation provider for Jev and later System One models.

  TypeSafe does not support chat, text generation, or arbitrary JSON schemas.

  State is text, JSON data, or a `ReqLLM.Context`. A context becomes a list of
  messages, each with its role and content parts in order. PNG and JPEG images
  in user messages are sent as request `assets`, each referenced from its place
  in the content, with the `TypeSafe-Danger-Zone-Images` header TypeSafe
  requires for experimental image input. TypeSafe rejects an image with a side
  under 280 or over 1568 pixels. ReqLLM does not resize images.

  Requests go to TypeSafe's global endpoint. Pass
  `base_url: "https://api.us.typesafe.ai"` to have them processed only in the US.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.Message.ContentPart

  use ReqLLM.Provider,
    id: :typesafe,
    default_base_url: "https://api.typesafe.ai",
    default_env_key: "TYPESAFE_API_KEY"

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["typesafe_systemone"]

  @impl ReqLLM.Provider
  def prepare_request(:evaluate, model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, endpoint} <-
           ReqLLM.Evaluation.Execution.endpoint(model, default_base_url(), opts),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts),
         {:ok, state, assets} <- compile_state(state, questions) do
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      http_opts = Keyword.get(opts, :req_http_options, [])

      request =
        Req.new(
          [
            url: ReqLLM.Evaluation.Execution.url(endpoint.base_url, endpoint.path),
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options([:operation, :model, :state, :questions, :assets])
        |> Req.Request.merge_options(
          operation: :evaluate,
          model:
            model.execution.evaluate[:provider_model_id] || model.provider_model_id || model.id,
          state: state,
          questions: questions,
          assets: assets,
          base_url: endpoint.base_url
        )
        |> put_images_header(assets)
        |> attach(model, Keyword.put(opts, :api_key, api_key))

      {:ok, request}
    else
      {:error, message} when is_binary(message) ->
        {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}

      {:error, _} = error ->
        error
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "operation #{inspect(operation)} is not supported by TypeSafe; use evaluate/4"
     )}
  end

  @impl ReqLLM.Provider
  def attach(request, model, opts) do
    api_key = ReqLLM.Keys.get!(model, opts)

    request
    |> Req.Request.put_header("authorization", "Bearer #{api_key}")
    |> ReqLLM.Step.Retry.attach(opts)
    |> ReqLLM.Step.Error.attach()
    |> Req.Request.prepend_request_steps(llm_encode_body: &encode_body/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Telemetry.attach(model, opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, opts)
  end

  @impl ReqLLM.Provider
  def attach_stream(_model, _context, _opts, _finch_name) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "streaming is not supported by TypeSafe; use evaluate/4"
     )}
  end

  @impl ReqLLM.Provider
  def build_body(request) do
    body = %{
      model: request.options[:model],
      state: request.options[:state],
      questions: Codec.normalize_questions(request.options[:questions])
    }

    case request.options[:assets] do
      assets when is_map(assets) and map_size(assets) > 0 -> Map.put(body, :assets, assets)
      _none -> body
    end
  end

  @impl ReqLLM.Provider
  def encode_body(request) do
    ReqLLM.Provider.Defaults.encode_body_from_map(request, build_body(request))
  end

  @impl ReqLLM.Provider
  def decode_response({request, %Req.Response{status: status} = response})
      when status in 200..299 do
    body = ensure_parsed_body(response.body)

    case Codec.decode_response(body, :typesafe) do
      {:ok, result} ->
        {request, %{response | body: result}}

      _ ->
        {request,
         ReqLLM.Error.API.Response.exception(
           reason: "Invalid TypeSafe evaluation response",
           status: status,
           response_body: body
         )}
    end
  end

  def decode_response({request, %Req.Response{status: status} = response}) do
    {request,
     ReqLLM.Error.API.Response.exception(
       reason: "TypeSafe evaluation failed",
       status: status,
       response_body: ensure_parsed_body(response.body)
     )}
  end

  @impl ReqLLM.Provider
  def extract_usage(%{"usage" => usage}, _model) when is_map(usage), do: {:ok, usage}
  def extract_usage(_, _), do: {:error, :no_usage_found}

  defp put_images_header(request, assets) when map_size(assets) == 0, do: request

  defp put_images_header(request, _assets),
    do: Req.Request.put_header(request, "typesafe-danger-zone-images", "true")

  defp compile_state(%ReqLLM.Context{messages: []}, _questions),
    do: invalid("TypeSafe context state must contain at least one message")

  defp compile_state(%ReqLLM.Context{messages: messages}, questions) when is_list(messages) do
    assets = %{items: %{}, next: 1, reserved: reserved_references(messages, questions)}

    messages
    |> Enum.reduce_while({:ok, [], assets}, fn message, {:ok, compiled, assets} ->
      case compile_message(message, assets) do
        {:ok, state_message, assets} -> {:cont, {:ok, [state_message | compiled], assets}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, compiled, assets} -> {:ok, Enum.reverse(compiled), assets.items}
      error -> error
    end
  end

  defp compile_state(%ReqLLM.Context{}, _questions),
    do: invalid("TypeSafe context messages must be a list")

  defp compile_state(state, _questions), do: {:ok, state, %{}}

  defp compile_message(%ReqLLM.Message{tool_calls: [_ | _]}, _assets),
    do: invalid("TypeSafe context state does not support tool calls")

  defp compile_message(%ReqLLM.Message{role: role, content: [_ | _] = content}, assets)
       when role in [:user, :system, :assistant] do
    content
    |> Enum.reduce_while({:ok, [], assets}, fn part, {:ok, parts, assets} ->
      case compile_content_part(role, part, assets) do
        {:ok, state_part, assets} -> {:cont, {:ok, [state_part | parts], assets}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parts, assets} ->
        {:ok, %{"role" => Atom.to_string(role), "content" => Enum.reverse(parts)}, assets}

      error ->
        error
    end
  end

  defp compile_message(%ReqLLM.Message{role: role, content: []}, _assets)
       when role in [:user, :system, :assistant],
       do: invalid("TypeSafe #{role} messages must have content")

  defp compile_message(%ReqLLM.Message{role: role}, _assets),
    do: invalid("TypeSafe context state does not support #{role} messages")

  defp compile_message(_message, _assets),
    do: invalid("TypeSafe context messages must be ReqLLM.Message structs")

  defp compile_content_part(_role, %ContentPart{type: :text, text: text}, assets) do
    if is_binary(text) and String.valid?(text),
      do: {:ok, text, assets},
      else: invalid("TypeSafe message text must be valid UTF-8")
  end

  defp compile_content_part(
         :user,
         %ContentPart{type: :image, data: data, media_type: media_type},
         assets
       )
       when is_binary(data) and byte_size(data) > 0 do
    case image_format(media_type) do
      {:ok, format} ->
        hash = :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower) |> binary_part(0, 16)
        {reference, next} = image_reference(assets.next, hash, assets.reserved)

        asset = %{
          "type" => "image",
          "format" => format,
          "data_base64" => Base.encode64(data)
        }

        items = Map.put(assets.items, reference, asset)
        {:ok, reference, %{assets | items: items, next: next}}

      :error ->
        invalid("TypeSafe accepts PNG and JPEG images, not #{inspect(media_type)}")
    end
  end

  defp compile_content_part(:user, %ContentPart{type: :image}, _assets),
    do: invalid("TypeSafe image data must be a non-empty binary")

  defp compile_content_part(:user, %ContentPart{type: :image_url}, _assets),
    do: invalid("TypeSafe accepts images as data, not by URL")

  defp compile_content_part(role, %ContentPart{type: type}, _assets)
       when type in [:image, :image_url],
       do: invalid("TypeSafe accepts images only in user messages, not #{role} messages")

  defp compile_content_part(_role, %ContentPart{type: type}, _assets),
    do: invalid("TypeSafe context state does not support #{type} content")

  defp compile_content_part(_role, _part, _assets),
    do: invalid("TypeSafe message content must be ReqLLM.Message.ContentPart structs")

  # TypeSafe replaces references even inside longer strings. Reserve literal
  # references in messages and questions so that replay stays deterministic.
  defp reserved_references(messages, questions) do
    texts =
      for %ReqLLM.Message{content: parts} when is_list(parts) <- messages,
          %ContentPart{type: :text, text: text} when is_binary(text) <- parts,
          do: text

    for value <- [Jason.encode!(questions) | texts],
        [reference] <- Regex.scan(~r/image-[0-9]+-[0-9a-f]{16}/, value),
        into: MapSet.new(),
        do: reference
  end

  defp image_reference(position, hash, reserved) do
    reference = "image-#{position}-#{hash}"

    if MapSet.member?(reserved, reference),
      do: image_reference(position + 1, hash, reserved),
      else: {reference, position + 1}
  end

  defp image_format("image/png"), do: {:ok, "png"}
  defp image_format(type) when type in ["image/jpeg", "image/jpg"], do: {:ok, "jpg"}
  defp image_format(_type), do: :error

  defp invalid(message),
    do: {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}
end
