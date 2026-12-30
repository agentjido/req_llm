defmodule ReqLLM.Response.GeneratedMedia do
  @moduledoc false

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response.MediaCapture
  import ReqLLM.MapAccess, only: [get: 2]

  @unknown "application/octet-stream"
  @origin ["req_llm", "generated_media"]

  @spec parts(ReqLLM.Response.t()) :: [ContentPart.t()]
  def parts(%{message: message, provider_meta: meta}) do
    assistant_parts(message)
    |> Kernel.++(captured_parts(meta))
    |> Kernel.++(interpreter_images(meta))
    |> Kernel.++(citations(meta))
    |> unique()
  end

  @doc false
  @spec cached_stream_meta(ReqLLM.Response.t()) :: map()
  def cached_stream_meta(%{message: message, provider_meta: meta}) do
    direct = Enum.map(assistant_parts(message), &{&1, get_in(&1.metadata, @origin)})
    entries = direct ++ MediaCapture.entries(meta)
    MediaCapture.put(meta, %MediaCapture{reversed: Enum.reverse(entries)})
  end

  defp captured_parts(meta) do
    Enum.map(MediaCapture.entries(meta), fn {part, info} ->
      annotate(part, info)
    end)
  end

  defp assistant_parts(%{role: :assistant, content: parts}) when is_list(parts),
    do: Enum.flat_map(parts, &assistant_part/1)

  defp assistant_parts(_), do: []

  defp assistant_part(%ContentPart{
         type: :provider_block,
         metadata: %{provider: :anthropic},
         data: block
       }),
       do: anthropic_files(block)

  defp assistant_part(%ContentPart{type: type, metadata: meta} = part)
       when type in [:image, :image_url, :video_url, :file] and is_map(meta) do
    if get(meta, :thought) == true do
      []
    else
      part |> normalize_interactions() |> media(assistant_origin(part))
    end
  end

  defp assistant_part(_), do: []

  defp assistant_origin(part) do
    case ContentPart.provider_file_reference(part) do
      {:ok, ref} ->
        container = get(ref["metadata"], :container_id)

        %{
          "source" => "assistant",
          "scope" => if(container, do: "container", else: "file"),
          "container_id" => container
        }

      :error ->
        %{"source" => "assistant"}
    end
  end

  defp normalize_interactions(
         %{type: :file, file_id: uri, metadata: %{interactions_type: type}} = part
       )
       when type in ["audio", "video", "document"] and is_binary(uri) do
    if remote?(uri) and not ContentPart.owned_file?(part),
      do: %{part | url: uri, file_id: nil},
      else: part
  end

  defp normalize_interactions(%{type: :image_url, media_type: nil} = part),
    do: %{part | media_type: get(part.metadata, :mime_type)}

  defp normalize_interactions(part), do: part

  defp media(%{data: data} = part, info) when is_binary(data), do: [annotate(part, info)]

  defp media(%{url: "data:" <> uri} = part, info) do
    with ["image/" <> _ = mime, encoded] <- String.split(uri, ";base64,", parts: 2),
         {:ok, data} when data != "" <-
           Base.decode64(encoded, padding: false, ignore: :whitespace) do
      [annotate(ContentPart.image(data, mime, part.metadata), info)]
    else
      _ -> []
    end
  end

  defp media(%{url: url} = part, info) when is_binary(url) do
    if remote?(url), do: [annotate(part, info)], else: []
  end

  defp media(%{type: :file, file_id: id} = part, info) when is_binary(id) and id != "",
    do: [annotate(part, info)]

  defp media(_, _), do: []

  defp remote?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https", "gs"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp anthropic_files(block) do
    result = get(block, :content)
    type = output_type(get(block, :type), get(result, :type))

    info = %{
      "source" => "tool_output",
      "protocol" => "anthropic_messages",
      "scope" => "file",
      "tool_use_id" => get(block, :tool_use_id)
    }

    for output <- entries(result, :content),
        type != nil,
        get(output, :type) == type,
        id = get(output, :file_id),
        is_binary(id) and id != "" do
      file(output, id, info)
    end
  end

  defp output_type("code_execution_tool_result", type)
       when type in ["code_execution_result", "encrypted_code_execution_result"],
       do: "code_execution_output"

  defp output_type("bash_code_execution_tool_result", "bash_code_execution_result"),
    do: "bash_code_execution_output"

  defp output_type(_, _), do: nil

  defp interpreter_images(meta) do
    for item <- entries(get(meta, :code_interpreter), :items),
        get(item, :type) == "code_interpreter_call",
        get(item, :status) == "completed",
        {output, index} <- Enum.with_index(entries(item, :outputs)),
        get(output, :type) == "image",
        url = get(output, :url),
        is_binary(url),
        part <-
          media(ContentPart.image_url(url), %{
            "source" => "tool_output",
            "protocol" => "openai_responses",
            "item_id" => get(item, :id),
            "output_index" => index,
            "container_id" => get(item, :container_id)
          }) do
      part
    end
  end

  defp citations(meta) do
    for item <- entries(meta, :annotations),
        get(item, :type) == "container_file_citation",
        id = get(item, :file_id),
        is_binary(id) and id != "",
        container = get(item, :container_id),
        is_binary(container) and container != "" do
      file(item, id, %{
        "source" => "container_citation",
        "protocol" => "openai_responses",
        "scope" => "container",
        "container_id" => container
      })
    end
  end

  defp entries(map, key) do
    case get(map, key) do
      values when is_list(values) -> values
      _ -> []
    end
  end

  defp file(item, id, info) do
    info = Map.merge(info, %{"size" => get(item, :size), "expires_at" => get(item, :expires_at)})
    mime = text(item, :mime_type) || text(item, :media_type) || @unknown
    part = ContentPart.file_id(id, mime)
    annotate(%{part | filename: text(item, :filename)}, info)
  end

  defp text(item, key) do
    case get(item, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp normalize_image_type(%ContentPart{type: :image, data: data} = part) do
    type =
      case data do
        <<137, "PNG", 13, 10, 26, 10, _::binary>> -> "image/png"
        <<255, 216, 255, _::binary>> -> "image/jpeg"
        <<"RIFF", _::32, "WEBP", _::binary>> -> "image/webp"
        <<"GIF87a", _::binary>> -> "image/gif"
        <<"GIF89a", _::binary>> -> "image/gif"
        _ -> part.media_type
      end

    %{part | media_type: type}
  end

  defp normalize_image_type(part), do: part

  defp annotate(part, info) do
    namespace = Map.get(part.metadata, "req_llm")
    namespace = if is_map(namespace), do: namespace, else: %{}
    info = Map.filter(info, fn {_, v} -> (is_binary(v) and v != "") or is_integer(v) end)
    metadata = Map.put(part.metadata, "req_llm", Map.put(namespace, "generated_media", info))
    normalize_image_type(%{part | metadata: metadata})
  end

  defp unique(parts) do
    {order, indexed} =
      Enum.reduce(parts, {[], %{}}, fn part, {order, indexed} ->
        key = identity(part, get_in(part.metadata, @origin))

        case Map.fetch(indexed, key) do
          :error -> {[key | order], Map.put(indexed, key, part)}
          {:ok, first} -> {order, Map.put(indexed, key, enrich(first, part))}
        end
      end)

    Enum.reverse(order) |> Enum.map(&Map.fetch!(indexed, &1))
  end

  defp identity(%{file_id: id} = part, info) when is_binary(id) do
    owner =
      case ContentPart.provider_file_reference(part) do
        {:ok, ref} -> ref["provider"]
        :error -> info["protocol"]
      end

    {:file, owner, info["scope"], info["container_id"], id}
  end

  defp identity(%{url: url}, _) when is_binary(url), do: {:uri, url}
  defp identity(_, %{"item_id" => id, "output_index" => index}), do: {:item, id, index}
  defp identity(_, _), do: make_ref()

  defp enrich(first, next) do
    info = Map.merge(get_in(next.metadata, @origin), get_in(first.metadata, @origin))

    mime =
      if first.media_type in [nil, @unknown],
        do: next.media_type || first.media_type,
        else: first.media_type

    annotate(%{first | filename: first.filename || next.filename, media_type: mime}, info)
  end
end
