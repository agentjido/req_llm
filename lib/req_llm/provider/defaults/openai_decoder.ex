defmodule ReqLLM.Provider.Defaults.OpenAIDecoder do
  @moduledoc false

  alias ReqLLM.StreamChunk

  @spec decode_openai_message(term()) :: [StreamChunk.t()]
  def decode_openai_message(message) when is_map(message) do
    content_chunks = decode_openai_content(message)
    reasoning_chunks = decode_openai_reasoning(message)
    image_chunks = decode_openai_images(message)
    tool_call_chunks = decode_openai_tool_calls(message)
    content_chunks ++ reasoning_chunks ++ image_chunks ++ tool_call_chunks
  end

  def decode_openai_message(_), do: []

  defp decode_openai_content(%{"content" => content}) when is_binary(content) and content != "" do
    [ReqLLM.StreamChunk.text(content)]
  end

  defp decode_openai_content(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(&decode_openai_content_part/1)
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_content(%{"audio" => %{"transcript" => transcript}})
       when is_binary(transcript) and transcript != "" do
    [ReqLLM.StreamChunk.text(transcript)]
  end

  defp decode_openai_content(_), do: []

  defp decode_openai_reasoning(%{"reasoning" => reasoning})
       when is_binary(reasoning) and reasoning != "" do
    [ReqLLM.StreamChunk.thinking(reasoning)]
  end

  defp decode_openai_reasoning(%{"reasoning_content" => reasoning})
       when is_binary(reasoning) and reasoning != "" do
    [ReqLLM.StreamChunk.thinking(reasoning)]
  end

  defp decode_openai_reasoning(_), do: []

  defp decode_openai_tool_calls(%{"tool_calls" => tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(&decode_openai_tool_call/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_tool_calls(_), do: []

  defp decode_openai_images(%{"images" => images}) when is_list(images) do
    Enum.flat_map(images, &decode_openai_content_part/1)
  end

  defp decode_openai_images(_), do: []

  @spec openai_reasoning_details_chunks(term(), atom() | nil) :: [StreamChunk.t()]
  def openai_reasoning_details_chunks(%{"reasoning_details" => details}, provider)
      when is_list(details) and details != [] do
    case decode_openai_reasoning_details(details, provider) do
      [] -> []
      normalized_details -> [ReqLLM.StreamChunk.meta(%{reasoning_details: normalized_details})]
    end
  end

  def openai_reasoning_details_chunks(_raw_message, _provider), do: []

  @spec decode_openai_reasoning_details(list(), atom() | nil) ::
          [ReqLLM.Message.ReasoningDetails.t()]
  def decode_openai_reasoning_details(details, provider) when is_list(details) do
    details
    |> Enum.with_index()
    |> Enum.map(&decode_openai_reasoning_detail(&1, provider))
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_reasoning_detail(
         {%ReqLLM.Message.ReasoningDetails{} = detail, _fallback_index},
         _provider
       ) do
    detail
  end

  defp decode_openai_reasoning_detail({raw, fallback_index}, provider) when is_map(raw) do
    ReqLLM.Message.ReasoningDetails.from_openai_compatible(raw, provider, fallback_index)
  end

  defp decode_openai_reasoning_detail(_detail, _provider), do: nil

  defp decode_openai_content_part(%{"type" => "text", "text" => text}) do
    [ReqLLM.StreamChunk.text(text)]
  end

  defp decode_openai_content_part(%{"type" => "thinking", "thinking" => thinking}) do
    decode_openai_thinking_content(thinking)
  end

  defp decode_openai_content_part(%{
         "type" => "image_url",
         "image_url" => %{"url" => url} = image_url
       })
       when is_binary(url) do
    metadata = Map.delete(image_url, "url")
    decode_openai_image_url(url, metadata)
  end

  defp decode_openai_content_part(%{"type" => "image_url", "image_url" => url})
       when is_binary(url) do
    decode_openai_image_url(url, %{})
  end

  defp decode_openai_content_part(_), do: []

  defp decode_openai_image_url(url, metadata) do
    content_part =
      case decode_image_data_uri(url) do
        {:ok, data, media_type} ->
          ReqLLM.Message.ContentPart.image(data, media_type, metadata)

        :error ->
          ReqLLM.Message.ContentPart.image_url(url, metadata)
      end

    [ReqLLM.StreamChunk.content_part(content_part)]
  end

  defp decode_image_data_uri("data:" <> data_uri) do
    with [media_type, encoded] when media_type != "" <-
           String.split(data_uri, ";base64,", parts: 2),
         {:ok, data} <- decode_base64_image(encoded) do
      {:ok, data, media_type}
    else
      _ -> :error
    end
  end

  defp decode_image_data_uri(_url), do: :error

  defp decode_base64_image(encoded) do
    case Base.decode64(encoded, ignore: :whitespace) do
      :error -> Base.decode64(encoded, padding: false, ignore: :whitespace)
      decoded -> decoded
    end
  end

  defp decode_openai_thinking_content(thinking) when is_binary(thinking) do
    [ReqLLM.StreamChunk.thinking(thinking)]
  end

  defp decode_openai_thinking_content(thinking) when is_list(thinking) do
    thinking
    |> Enum.flat_map(&decode_openai_thinking_part/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_thinking_content(_), do: []

  defp decode_openai_thinking_part(%{"type" => "text", "text" => text})
       when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(%{"text" => text}) when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(text) when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(_), do: []

  defp decode_openai_tool_call(%{
         "id" => id,
         "type" => "function",
         "function" => %{"name" => name, "arguments" => args_json}
       }) do
    build_openai_tool_call_chunk(name, args_json, %{id: id})
  end

  # Mistral API omits "type" field - add it and delegate
  defp decode_openai_tool_call(
         %{"id" => _, "function" => %{"name" => _, "arguments" => _}} = call
       ) do
    decode_openai_tool_call(Map.put(call, "type", "function"))
  end

  defp decode_openai_tool_call(_), do: nil

  @spec decode_openai_delta(term()) :: [StreamChunk.t()]
  def decode_openai_delta(delta) when is_map(delta) do
    content_chunks = decode_openai_content(delta)
    reasoning_chunks = decode_openai_reasoning(delta)
    image_chunks = decode_openai_images(delta)
    tool_call_chunks = decode_openai_tool_call_deltas(delta)

    content_chunks ++ reasoning_chunks ++ image_chunks ++ tool_call_chunks
  end

  def decode_openai_delta(_), do: []

  defp decode_openai_tool_call_deltas(%{"tool_calls" => tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(&decode_openai_tool_call_delta/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_tool_call_deltas(_), do: []

  # Handle complete tool call delta with all fields
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "index" => index,
         "function" => %{"name" => name, "arguments" => args_json}
       })
       when is_binary(name) do
    build_openai_tool_call_chunk(name, args_json, %{id: id, index: index})
  end

  # Handle tool call delta with only name (arguments may come in later chunks)
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "index" => index,
         "function" => %{"name" => name}
       })
       when is_binary(name) do
    ReqLLM.StreamChunk.tool_call(name, %{}, %{
      id: id,
      index: index,
      expects_arg_fragments: true
    })
  end

  # Mistral API omits "type" field - add it and delegate (must come before partial handlers)
  defp decode_openai_tool_call_delta(
         %{"id" => _, "function" => %{"name" => _, "arguments" => _}} = call
       )
       when not is_map_key(call, "type") do
    decode_openai_tool_call_delta(Map.put(call, "type", "function"))
  end

  # Handle partial argument chunks by storing them as metadata
  defp decode_openai_tool_call_delta(%{
         "function" => %{"arguments" => args_fragment},
         "index" => index
       }) do
    # Create a meta chunk that carries argument fragments for accumulation
    ReqLLM.StreamChunk.meta(%{
      tool_call_args: %{
        index: index,
        fragment: args_fragment
      }
    })
  end

  # Handle tool call without index field (legacy or non-streaming format)
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "function" => %{"name" => name, "arguments" => args_json}
       })
       when is_binary(name) do
    build_openai_tool_call_chunk(name, args_json, %{id: id})
  end

  # Handle malformed tool call deltas (some APIs send incomplete structures)
  defp decode_openai_tool_call_delta(%{"type" => "function", "function" => %{"name" => nil}}) do
    nil
  end

  defp decode_openai_tool_call_delta(%{"type" => "function", "function" => %{}}) do
    nil
  end

  defp decode_openai_tool_call_delta(_), do: nil

  defp build_openai_tool_call_chunk(name, args_json, metadata) do
    case Jason.decode(args_json || "{}") do
      {:ok, decoded_args} ->
        {arguments, extra_metadata} = normalize_tool_call_arguments(decoded_args, args_json)
        ReqLLM.StreamChunk.tool_call(name, arguments, Map.merge(metadata, extra_metadata))

      {:error, _reason} ->
        ReqLLM.StreamChunk.tool_call(
          name,
          %{},
          Map.merge(metadata, %{
            invalid_arguments: true,
            raw_arguments: args_json,
            unparseable_arguments: true
          })
        )
    end
  end

  defp normalize_tool_call_arguments(arguments, _raw_arguments) when is_map(arguments) do
    {arguments, %{}}
  end

  defp normalize_tool_call_arguments(arguments, raw_arguments) do
    {%{},
     %{
       invalid_arguments: true,
       raw_arguments: raw_arguments,
       decoded_arguments: arguments
     }}
  end

  @spec parse_openai_usage(term(), term()) :: map()
  def parse_openai_usage(usage, choices \\ [])

  def parse_openai_usage(usage, choices) when is_map(usage) do
    input = openai_usage_counter(usage, "prompt_tokens")
    output = openai_usage_counter(usage, "completion_tokens")
    total = openai_usage_counter(usage, "total_tokens", openai_total_tokens(input, output))
    tool_use_input_tokens = openai_usage_counter(usage, "tool_use_input_tokens", nil)

    reasoning_from_details =
      openai_usage_detail(usage, "completion_tokens_details", "reasoning_tokens")

    reasoning_tokens =
      case ReqLLM.Usage.Normalize.normalize_counter(reasoning_from_details) do
        value when value in [nil, 0] -> infer_reasoning_from_choices(choices, output)
        value -> value
      end

    cached_tokens =
      case openai_usage_detail(usage, "prompt_tokens_details", "cached_tokens") do
        nil -> openai_usage_counter(usage, "prompt_cache_hit_tokens", nil)
        count -> count
      end

    cache_creation_tokens =
      openai_usage_detail(usage, "prompt_tokens_details", "cache_write_tokens")

    base = %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total,
      cached_tokens: openai_usage_default(cached_tokens, 0),
      reasoning_tokens: reasoning_tokens,
      usage_reported: %{
        input: not is_nil(usage["prompt_tokens"]),
        output: not is_nil(usage["completion_tokens"]),
        cache_read: not is_nil(cached_tokens),
        cache_write: not is_nil(cache_creation_tokens)
      }
    }

    base =
      base
      |> maybe_put_tool_use_input_tokens(tool_use_input_tokens)
      |> maybe_put_cache_creation_tokens(cache_creation_tokens)
      |> maybe_mark_invalid_openai_details(usage)

    extra =
      Map.drop(
        usage,
        [
          "prompt_tokens",
          "completion_tokens",
          "total_tokens",
          "tool_use_input_tokens",
          "prompt_tokens_details",
          "completion_tokens_details"
        ] ++ openai_internal_usage_keys()
      )

    Map.merge(base, extra)
  end

  def parse_openai_usage(_, _choices),
    do: %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      usage_reported: %{input: false, output: false}
    }

  defp openai_usage_counter(usage, key, default \\ 0) do
    usage
    |> Map.get(key)
    |> openai_usage_default(default)
    |> ReqLLM.Usage.Normalize.normalize_counter()
  end

  defp openai_usage_default(nil, default), do: default
  defp openai_usage_default(value, _default), do: value

  defp openai_usage_detail(usage, key, field) do
    case Map.get(usage, key) do
      details when is_map(details) -> Map.get(details, field)
      _ -> nil
    end
  end

  defp openai_total_tokens(input, output) when is_number(input) and is_number(output),
    do: input + output

  defp openai_total_tokens(_input, _output), do: nil

  defp maybe_mark_invalid_openai_details(base, usage) do
    valid? =
      Enum.all?(["prompt_tokens_details", "completion_tokens_details"], fn key ->
        value = Map.get(usage, key)
        is_nil(value) or is_map(value)
      end)

    if valid?, do: base, else: Map.put(base, :billing_usage_complete, false)
  end

  defp openai_internal_usage_keys do
    keys = [
      :input,
      :output,
      :reasoning,
      :cached_input,
      :cache_creation,
      :input_tokens,
      :output_tokens,
      :total_tokens,
      :cache_read_tokens,
      :cache_write_tokens,
      :cached_tokens,
      :cache_creation_tokens,
      :reasoning_tokens,
      :tool_use_input_tokens,
      :cache_write_tokens_by_ttl,
      :usage_reported,
      :billing_usage_complete,
      :input_includes_cached,
      :add_reasoning_to_cost
    ]

    keys ++ Enum.map(keys, &Atom.to_string/1)
  end

  defp maybe_put_cache_creation_tokens(usage, nil), do: usage

  defp maybe_put_cache_creation_tokens(usage, tokens),
    do: Map.put(usage, :cache_creation_tokens, tokens)

  defp maybe_put_tool_use_input_tokens(usage, nil), do: usage

  defp maybe_put_tool_use_input_tokens(usage, tokens),
    do: Map.put(usage, :tool_use_input_tokens, tokens)

  # DeepSeek R1 models return reasoning in "reasoning_content" field
  # When present, we use completion_tokens as reasoning_tokens
  defp infer_reasoning_from_choices(choices, completion_tokens) when is_list(choices) do
    has_reasoning_content =
      Enum.any?(choices, fn choice ->
        case get_in(choice, ["message", "reasoning_content"]) do
          content when is_binary(content) and content != "" -> true
          _ -> false
        end
      end)

    if has_reasoning_content, do: completion_tokens, else: 0
  end

  defp infer_reasoning_from_choices(_, _), do: 0

  @spec parse_openai_finish_reason(term()) ::
          :stop | :length | :tool_calls | :content_filter | :error | nil
  def parse_openai_finish_reason("stop"), do: :stop
  def parse_openai_finish_reason("length"), do: :length
  def parse_openai_finish_reason("tool_calls"), do: :tool_calls
  def parse_openai_finish_reason("content_filter"), do: :content_filter
  def parse_openai_finish_reason("max_tokens"), do: :length
  def parse_openai_finish_reason("max_output_tokens"), do: :length
  def parse_openai_finish_reason(reason) when is_binary(reason), do: :error
  def parse_openai_finish_reason(_), do: nil
end
