defmodule ReqLLM.Providers.OpenRouter do
  @moduledoc """
  OpenRouter provider – OpenAI Chat Completions compatible with OpenRouter's unified API.

  ## Implementation

  Uses built-in OpenAI-style encoding/decoding defaults.
  No custom wrapper modules – leverages the standard OpenAI-compatible implementations.

  ## OpenRouter-Specific Extensions

  Beyond standard OpenAI parameters, OpenRouter supports:
  - `openrouter_models` - Array of model IDs for routing/fallback preferences
  - `openrouter_route` - Routing strategy (e.g., "fallback")
  - `openrouter_provider` - Provider preferences object for routing decisions
  - `openrouter_transforms` - Array of prompt transforms to apply
  - `openrouter_top_k` - Top-k sampling (not available for OpenAI models)
  - `openrouter_repetition_penalty` - Repetition penalty for reducing repetitive text
  - `openrouter_min_p` - Minimum probability threshold for sampling
  - `openrouter_top_a` - Top-a sampling parameter
  - `openrouter_structured_output_mode` - Enables `:json_schema` structured output (when tool
    calls are not supported)
  - `openrouter_usage` - Usage options (e.g., `%{include: true}`)
  - `openrouter_plugins` - Array of plugins (e.g., `[%{id: "web"}]`)
  - `openrouter_session_id` - Session ID for grouping related requests in OpenRouter
  - `openrouter_prompt_cache_key` - Prompt cache key, sent as `prompt_cache_key` for cache-aware
    routing
  - `openrouter_safety_settings` - Google safety filter settings, forwarded to Gemini models
  - `app_referer` - HTTP-Referer header for app identification
  - `app_title` - X-Title header for app title in rankings

  ## App Attribution Headers

  OpenRouter supports optional headers for app discoverability:
  - Set `HTTP-Referer` header for app identification
  - Set `X-Title` header for app title in rankings

  See `provider_schema/0` for the complete OpenRouter-specific schema and
  `ReqLLM.Provider.Options` for inherited OpenAI parameters.

  ## Configuration

      # Add to .env file
      OPENROUTER_API_KEY=sk-or-...
  """

  use ReqLLM.Provider,
    id: :openrouter,
    default_base_url: "https://openrouter.ai/api/v1",
    default_env_key: "OPENROUTER_API_KEY"

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1, maybe_put: 3]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Evaluation.Codec, as: EvaluationCodec
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.OpenAICompatReasoning
  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.StructuredOutput

  require Logger

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["openrouter_decisions"]

  @provider_schema [
    openrouter_models: [
      type: {:list, :string},
      doc: "Array of model IDs for routing/fallback preferences"
    ],
    openrouter_route: [
      type: :string,
      doc: "Routing strategy (e.g., 'fallback')"
    ],
    openrouter_provider: [
      type: :map,
      doc: "Provider preferences object for routing decisions"
    ],
    openrouter_transforms: [
      type: {:list, :string},
      doc: "Array of prompt transforms to apply"
    ],
    openrouter_top_k: [
      type: :integer,
      doc: "Top-k sampling (not available for OpenAI models)"
    ],
    openrouter_repetition_penalty: [
      type: :float,
      doc: "Repetition penalty for reducing repetitive text"
    ],
    openrouter_min_p: [
      type: :float,
      doc: "Minimum probability threshold for sampling"
    ],
    openrouter_top_a: [
      type: :float,
      doc: "Top-a sampling parameter"
    ],
    openrouter_top_logprobs: [
      type: :integer,
      doc: "Number of top log probabilities to return"
    ],
    app_referer: [
      type: :string,
      doc: "HTTP-Referer header for app identification on OpenRouter"
    ],
    app_title: [
      type: :string,
      doc: "X-Title header for app title in OpenRouter rankings"
    ],
    response_format: [
      type: {:or, [:map, :keyword_list]},
      doc: "Response format (e.g. %{type: \"json_schema\"})"
    ],
    openrouter_structured_output_mode: [
      type: {:in, [:json_schema]},
      doc:
        "Structured output mode. Only :json_schema is supported, which enables JSON schema " <>
          "support instead of using tools. Useful when tool calls are not supported by the " <>
          "endpoint."
    ],
    openrouter_usage: [
      type: :map,
      doc: "OpenRouter usage options. Example: %{include: true}"
    ],
    openrouter_plugins: [
      type: {:list, :map},
      doc: "OpenRouter plugins. Example: [%{id: \"web\"}]"
    ],
    openrouter_session_id: [
      type: :string,
      doc: "OpenRouter session ID for grouping related LLM calls"
    ],
    openrouter_prompt_cache_key: [
      type: :string,
      doc:
        "Prompt cache key, sent as the top-level `prompt_cache_key` body field. Requests " <>
          "sharing a key are routed to keep their cached prefix warm"
    ],
    openrouter_safety_settings: [
      type: {:list, :map},
      doc:
        "Google safety filter settings, forwarded to Gemini models as the top-level " <>
          "`safety_settings` body field"
    ],
    dimensions: [
      type: :pos_integer,
      doc: "Number of dimensions for embedding models"
    ],
    encoding_format: [
      type: {:in, ["float", "base64"]},
      doc: "Format for embedding output"
    ],
    input_type: [
      type: :string,
      doc: "Embedding input type, such as search_query or search_document"
    ]
  ]

  @doc """
  Custom prepare_request for :object operations to maintain OpenRouter-specific max_tokens
  handling.

  Ensures that structured output requests have adequate token limits while delegating
  other operations to the default implementation.
  """
  @impl ReqLLM.Provider
  def prepare_request(:object, model_spec, prompt, opts) do
    provider_opts = Keyword.get(opts, :provider_options, [])
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)

    opts =
      if Keyword.get(provider_opts, :openrouter_structured_output_mode) == :json_schema do
        json_schema_map = ReqLLM.Schema.to_json(compiled_schema.schema)

        json_schema_payload = %{
          type: "json_schema",
          json_schema: %{
            name: "structured_output",
            strict: true,
            schema: json_schema_map
          }
        }

        updated_provider_opts =
          provider_opts
          |> Keyword.put(:response_format, json_schema_payload)
          |> Keyword.delete(:openrouter_structured_output_mode)

        opts
        |> Keyword.put(:provider_options, updated_provider_opts)
        |> Keyword.delete(:tools)
        |> Keyword.delete(:tool_choice)
      else
        StructuredOutput.inject_tool(opts, model_spec,
          delete_response_format: true,
          max_tokens_default: false,
          operation: nil
        )
      end

    opts =
      opts
      |> Options.put_model_max_tokens_default(model_spec, fallback: 4096)
      |> StructuredOutput.ensure_min_max_tokens(200)
      |> Keyword.put(:operation, :object)

    prepare_request(:chat, model_spec, prompt, opts)
  end

  def prepare_request(:evaluate, model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, opts} <- normalize_http_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts),
         {:ok, provider_preferences} <- evaluation_provider_preferences(opts),
         {:ok, endpoint} <-
           ReqLLM.Evaluation.Execution.endpoint(model, "https://openrouter.ai", opts) do
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      execution = model.execution.evaluate

      body =
        %{
          model: execution.provider_model_id,
          state: state,
          questions: EvaluationCodec.normalize_questions(questions)
        }
        |> maybe_put(:provider, provider_preferences)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      request =
        HTTPRequest.build(
          method: :post,
          url: ReqLLM.Evaluation.Execution.url(endpoint.base_url, endpoint.path),
          headers: headers,
          opts: opts,
          default_timeout: timeout,
          default_pool_timeout: true,
          request_options: %{json: body},
          private: HTTPRequest.base_private(__MODULE__, model, :evaluate, opts)
        )
        |> maybe_add_attribution_headers(opts)

      {:ok, request}
    else
      {:error, message} when is_binary(message) ->
        {:error, Parameter.exception(parameter: message)}

      {:error, _} = error ->
        error
    end
  end

  def prepare_request(:transcription, model_spec, audio_data, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec) do
      media_type = Keyword.get(opts, :media_type, "audio/mpeg")
      language = Keyword.get(opts, :language)
      provider_options = Keyword.get(opts, :provider_options, [])
      timeout = Keyword.get(opts, :receive_timeout, 120_000)

      body =
        %{
          model: model.provider_model_id || model.id,
          input_audio: %{
            data: Base.encode64(audio_data),
            format: ReqLLM.Provider.Defaults.media_type_to_extension(media_type)
          }
        }
        |> maybe_put(:language, language)
        |> add_transcription_provider_options(provider_options)

      api_key = ReqLLM.Keys.get!(model, opts)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      private =
        HTTPRequest.base_private(__MODULE__, model, :transcription, opts, %{
          audio_bytes: byte_size(audio_data),
          media_type: media_type
        })

      request =
        HTTPRequest.build(
          method: :post,
          base_url: Keyword.get(opts, :base_url, base_url()),
          url: "/audio/transcriptions",
          headers: headers,
          opts: opts,
          default_timeout: timeout,
          default_pool_timeout: true,
          request_options: %{json: body},
          private: private
        )
        |> maybe_add_attribution_headers(opts)

      {:ok, request}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    with :ok <- maybe_validate_stream_content(input, opts),
         {:ok, request} <-
           ReqLLM.Provider.Defaults.prepare_request(
             __MODULE__,
             operation,
             model_spec,
             input,
             opts
           ) do
      processed_opts = Request.get_private(request, :options) || opts
      {:ok, maybe_add_attribution_headers(request, processed_opts)}
    end
  end

  @impl ReqLLM.Provider
  def translate_options(_operation, model, opts) do
    warnings = []

    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)

    opts =
      case reasoning_effort do
        :none -> Keyword.put(opts, :reasoning_effort, "none")
        :minimal -> Keyword.put(opts, :reasoning_effort, "minimal")
        :low -> Keyword.put(opts, :reasoning_effort, "low")
        :medium -> Keyword.put(opts, :reasoning_effort, "medium")
        :high -> Keyword.put(opts, :reasoning_effort, "high")
        :xhigh -> Keyword.put(opts, :reasoning_effort, "xhigh")
        :default -> opts
        nil -> opts
        other -> Keyword.put(opts, :reasoning_effort, other)
      end

    opts = Keyword.delete(opts, :reasoning_token_budget)

    legacy_mappings = [
      {:models, :openrouter_models},
      {:route, :openrouter_route},
      {:provider, :openrouter_provider},
      {:transforms, :openrouter_transforms},
      {:top_k, :openrouter_top_k},
      {:repetition_penalty, :openrouter_repetition_penalty},
      {:min_p, :openrouter_min_p},
      {:top_a, :openrouter_top_a},
      {:top_logprobs, :openrouter_top_logprobs}
    ]

    {opts, warnings} =
      Enum.reduce(legacy_mappings, {opts, warnings}, fn {legacy_key, new_key},
                                                        {acc_opts, acc_warnings} ->
        case Keyword.pop(acc_opts, legacy_key) do
          {nil, remaining_opts} ->
            {remaining_opts, acc_warnings}

          {value, remaining_opts} ->
            warning = "#{legacy_key} is deprecated, use #{new_key} instead"
            {Keyword.put(remaining_opts, new_key, value), [warning | acc_warnings]}
        end
      end)

    {top_k, opts} = Keyword.pop(opts, :openrouter_top_k)

    {opts, warnings} =
      if top_k && String.starts_with?(model.id, "openai/") do
        warning =
          "openrouter_top_k is not available for OpenAI models on OpenRouter and will be ignored"

        {opts, [warning | warnings]}
      else
        opts = if top_k, do: Keyword.put(opts, :openrouter_top_k, top_k), else: opts
        {opts, warnings}
      end

    {opts, Enum.reverse(warnings)}
  end

  @doc """
  Custom body building that adds OpenRouter-specific extensions to the default OpenAI-compatible
  format.

  Adds support for OpenRouter routing and sampling parameters:
  - models (routing preferences)
  - route (routing strategy)
  - provider (provider preferences)
  - transforms (prompt transforms)
  - top_k, repetition_penalty, min_p, top_a (sampling parameters)
  - top_logprobs (log probabilities)
  """
  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    original_context =
      if match?(%ReqLLM.Context{}, input), do: input, else: Keyword.get(opts, :context)

    stripped_input = OpenAICompatReasoning.strip_from_context(input)
    stripped_opts = OpenAICompatReasoning.strip_from_opts(opts)

    ReqLLM.Provider.Defaults.default_build_body(operation, model, stripped_input, stripped_opts)
    |> encode_openrouter_content_parts(original_context)
    |> add_embedding_options(operation, opts)
    |> translate_tool_choice_format()
    |> OpenAICompatReasoning.encode_in_messages(
      original_context,
      &encode_single_reasoning_detail/1
    )
    |> maybe_put(:models, opts[:openrouter_models])
    |> maybe_put(:route, opts[:openrouter_route])
    |> maybe_put(:provider, opts[:openrouter_provider])
    |> maybe_put(:transforms, opts[:openrouter_transforms])
    |> maybe_put(:top_k, opts[:openrouter_top_k])
    |> maybe_put(:repetition_penalty, opts[:openrouter_repetition_penalty])
    |> maybe_put(:min_p, opts[:openrouter_min_p])
    |> maybe_put(:top_a, opts[:openrouter_top_a])
    |> maybe_put(:top_logprobs, opts[:openrouter_top_logprobs])
    |> maybe_put(:reasoning_effort, opts[:reasoning_effort])
    |> maybe_put(:usage, opts[:openrouter_usage])
    |> maybe_put(:plugins, opts[:openrouter_plugins])
    |> maybe_put(:session_id, opts[:openrouter_session_id])
    |> maybe_put(:prompt_cache_key, opts[:openrouter_prompt_cache_key])
    |> maybe_put(:safety_settings, opts[:openrouter_safety_settings])
    |> add_openrouter_specific_options(opts)
    |> add_stream_options(opts)
  end

  defp encode_openrouter_content_parts(body, %ReqLLM.Context{} = context) do
    replace_openrouter_content_messages(body, context)
  end

  defp encode_openrouter_content_parts(body, _context), do: body

  defp replace_openrouter_content_messages(
         %{messages: encoded_messages} = body,
         context
       )
       when is_list(encoded_messages) do
    Map.put(
      body,
      :messages,
      encode_openrouter_content_messages(encoded_messages, context.messages)
    )
  end

  defp replace_openrouter_content_messages(
         %{"messages" => encoded_messages} = body,
         context
       )
       when is_list(encoded_messages) do
    Map.put(
      body,
      "messages",
      encode_openrouter_content_messages(encoded_messages, context.messages)
    )
  end

  defp replace_openrouter_content_messages(body, _context), do: body

  defp encode_openrouter_content_messages(encoded_messages, context_messages)
       when length(encoded_messages) == length(context_messages) do
    encoded_messages
    |> Enum.zip(context_messages)
    |> Enum.map(fn {encoded_message, context_message} ->
      encode_openrouter_content_message(encoded_message, context_message)
    end)
  end

  defp encode_openrouter_content_messages(encoded_messages, _context_messages),
    do: encoded_messages

  defp encode_openrouter_content_message(
         encoded_message,
         %ReqLLM.Message{content: content}
       )
       when is_list(content) do
    if Enum.any?(content, &openrouter_reencoded_content_part?/1) do
      rewrite_openrouter_message_content(encoded_message, content)
    else
      encoded_message
    end
  end

  defp encode_openrouter_content_message(encoded_message, _message),
    do: encoded_message

  defp rewrite_openrouter_message_content(%{content: encoded_content} = message, content)
       when is_list(encoded_content) do
    Map.put(message, :content, rewrite_openrouter_content(encoded_content, content))
  end

  defp rewrite_openrouter_message_content(%{"content" => encoded_content} = message, content)
       when is_list(encoded_content) do
    Map.put(message, "content", rewrite_openrouter_content(encoded_content, content))
  end

  defp rewrite_openrouter_message_content(message, _content), do: message

  defp rewrite_openrouter_content(encoded_content, content) do
    case rewrite_openrouter_content_parts(content, encoded_content, []) do
      {:ok, rewritten_content} ->
        rewritten_content

      :error ->
        raise ReqLLM.Error.Invalid.Message.exception(
                reason: "OpenRouter could not align encoded message content parts."
              )
    end
  end

  defp rewrite_openrouter_content_parts([], encoded_content, rewritten_content) do
    {:ok, Enum.reverse(rewritten_content, encoded_content)}
  end

  defp rewrite_openrouter_content_parts([part | parts], encoded_content, rewritten_content) do
    if openai_encoded_content_part?(part) do
      rewrite_openrouter_encoded_content_part(
        part,
        parts,
        encoded_content,
        rewritten_content
      )
    else
      rewrite_openrouter_content_parts(parts, encoded_content, rewritten_content)
    end
  end

  defp rewrite_openrouter_encoded_content_part(
         part,
         parts,
         [encoded_part | encoded_content],
         rewritten_content
       ) do
    rewritten_part = rewrite_openrouter_content_part(part, encoded_part)

    rewrite_openrouter_content_parts(
      parts,
      encoded_content,
      [rewritten_part | rewritten_content]
    )
  end

  defp rewrite_openrouter_encoded_content_part(_part, _parts, [], _rewritten_content),
    do: :error

  defp rewrite_openrouter_content_part(
         %ContentPart{type: :file, file_id: file_id},
         encoded_part
       )
       when is_binary(file_id) and file_id != "",
       do: encoded_part

  defp rewrite_openrouter_content_part(%ContentPart{data: data} = part, encoded_part)
       when is_binary(data) do
    cond do
      openrouter_input_audio_part?(part) ->
        data
        |> input_audio_content_part(openrouter_input_audio_format(part))
        |> merge_content_metadata(part.metadata)

      openrouter_audio_file_part?(part) ->
        raise ReqLLM.Error.Invalid.Message.exception(
                reason:
                  "OpenRouter chat audio input supports only mp3 and wav file parts; " <>
                    "got #{inspect(part.media_type)}."
              )

      openrouter_pdf_file_part?(part) ->
        openrouter_pdf_content_part(part)

      true ->
        encoded_part
    end
  end

  defp rewrite_openrouter_content_part(_part, encoded_part), do: encoded_part

  defp openai_encoded_content_part?(%ContentPart{type: type})
       when type in [:text, :image, :image_url],
       do: true

  defp openai_encoded_content_part?(%ContentPart{type: :file, file_id: file_id})
       when is_binary(file_id) and file_id != "",
       do: true

  defp openai_encoded_content_part?(%ContentPart{type: :file, data: data})
       when is_binary(data),
       do: true

  defp openai_encoded_content_part?(_part), do: false

  defp openrouter_reencoded_content_part?(part) do
    openrouter_input_audio_part?(part) or openrouter_audio_file_part?(part) or
      openrouter_pdf_file_part?(part)
  end

  defp openrouter_pdf_content_part(%ContentPart{data: data} = part) do
    %{
      type: "file",
      file: %{
        filename: openrouter_file_filename(part),
        file_data: "data:#{openrouter_file_media_type(part)};base64,#{Base.encode64(data)}"
      }
    }
  end

  defp input_audio_content_part(data, format) do
    %{
      type: "input_audio",
      input_audio: %{
        data: Base.encode64(data),
        format: format
      }
    }
  end

  defp openrouter_pdf_file_part?(%ContentPart{type: :file, data: data} = part)
       when is_binary(data) do
    part.media_type == "application/pdf" or openrouter_pdf_filename?(part.filename)
  end

  defp openrouter_pdf_file_part?(_part), do: false

  defp openrouter_audio_file_part?(%ContentPart{type: :file, data: data, media_type: media_type})
       when is_binary(data) and is_binary(media_type) do
    media_type
    |> normalize_openrouter_media_type()
    |> String.starts_with?("audio/")
  end

  defp openrouter_audio_file_part?(_part), do: false

  defp openrouter_input_audio_part?(%ContentPart{type: :file, data: data} = part)
       when is_binary(data) do
    is_binary(openrouter_input_audio_format(part))
  end

  defp openrouter_input_audio_part?(_part), do: false

  defp openrouter_input_audio_format(%ContentPart{media_type: media_type, filename: filename}) do
    case openrouter_audio_format_from_media_type(media_type) do
      format when is_binary(format) -> format
      nil -> openrouter_audio_format_from_non_audio_media_type(media_type, filename)
    end
  end

  defp openrouter_audio_format_from_media_type(media_type) when is_binary(media_type) do
    case normalize_openrouter_media_type(media_type) do
      "audio/mpeg" -> "mp3"
      "audio/mp3" -> "mp3"
      "audio/wav" -> "wav"
      "audio/wave" -> "wav"
      "audio/x-wav" -> "wav"
      _ -> nil
    end
  end

  defp openrouter_audio_format_from_media_type(_media_type), do: nil

  defp openrouter_audio_format_from_non_audio_media_type(media_type, filename)
       when is_binary(media_type) do
    if String.starts_with?(normalize_openrouter_media_type(media_type), "audio/") do
      nil
    else
      openrouter_audio_format_from_filename(filename)
    end
  end

  defp openrouter_audio_format_from_non_audio_media_type(_media_type, filename) do
    openrouter_audio_format_from_filename(filename)
  end

  defp normalize_openrouter_media_type(media_type) do
    media_type
    |> String.downcase()
    |> String.split(";", parts: 2)
    |> List.first()
    |> String.trim()
  end

  defp openrouter_audio_format_from_filename(filename) when is_binary(filename) do
    case filename |> String.downcase() |> Path.extname() do
      ".mp3" -> "mp3"
      ".wav" -> "wav"
      _ -> nil
    end
  end

  defp openrouter_audio_format_from_filename(_filename), do: nil

  defp openrouter_pdf_filename?(filename) when is_binary(filename) do
    filename
    |> String.downcase()
    |> String.ends_with?(".pdf")
  end

  defp openrouter_pdf_filename?(_filename), do: false

  defp openrouter_file_filename(%ContentPart{filename: filename})
       when is_binary(filename) and filename != "" do
    filename
  end

  defp openrouter_file_filename(_part), do: "document.pdf"

  defp openrouter_file_media_type(%ContentPart{media_type: media_type, filename: filename}) do
    cond do
      openrouter_pdf_filename?(filename) -> "application/pdf"
      is_binary(media_type) and media_type != "" -> media_type
      true -> "application/pdf"
    end
  end

  @passthrough_content_metadata_keys [:cache_control, "cache_control"]

  defp merge_content_metadata(base, metadata) when is_map(metadata) and map_size(metadata) > 0 do
    passthrough =
      metadata
      |> Map.take(@passthrough_content_metadata_keys)
      |> Map.new(fn
        {"cache_control", value} -> {:cache_control, value}
        {key, value} -> {key, value}
      end)

    Map.merge(base, passthrough)
  end

  defp merge_content_metadata(base, _metadata), do: base

  defp maybe_validate_stream_content(%ReqLLM.Context{} = context, opts) do
    if Keyword.get(opts, :stream, false) == true do
      validate_openrouter_stream_content(context)
    else
      :ok
    end
  end

  defp maybe_validate_stream_content(_input, _opts), do: :ok

  defp validate_openrouter_stream_content(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    messages
    |> Stream.flat_map(&openrouter_message_content/1)
    |> Enum.find_value(:ok, &unsupported_openrouter_audio_error/1)
  end

  defp openrouter_message_content(%ReqLLM.Message{content: content}) when is_list(content),
    do: content

  defp openrouter_message_content(_message), do: []

  defp unsupported_openrouter_audio_error(part) do
    if openrouter_audio_file_part?(part) and not openrouter_input_audio_part?(part) do
      {:error,
       ReqLLM.Error.Invalid.Message.exception(
         reason:
           "OpenRouter chat audio input supports only mp3 and wav file parts; " <>
             "got #{inspect(part.media_type)}."
       )}
    end
  end

  defp add_embedding_options(body, :embedding, request_options) do
    put_embedding_options(body, request_options)
  end

  defp add_embedding_options(body, _operation, request_options) do
    if request_options[:operation] == :embedding do
      put_embedding_options(body, request_options)
    else
      body
    end
  end

  defp put_embedding_options(body, request_options) do
    body
    |> maybe_put(:dimensions, embedding_option(request_options, :dimensions))
    |> maybe_put(:encoding_format, embedding_option(request_options, :encoding_format))
    |> maybe_put(:input_type, embedding_option(request_options, :input_type))
  end

  defp embedding_option(request_options, key) do
    request_options[key] || get_in(request_options, [:provider_options, key])
  end

  defp add_transcription_provider_options(body, opts) do
    body
    |> maybe_put(:provider, option_value(opts, :openrouter_provider))
    |> maybe_put(:temperature, option_value(opts, :temperature))
  end

  defp option_value(opts, key) when is_list(opts) do
    if Keyword.keyword?(opts), do: Keyword.get(opts, key), else: nil
  end

  defp option_value(opts, key) when is_map(opts) do
    Map.get(opts, key) || Map.get(opts, Atom.to_string(key))
  end

  defp option_value(_opts, _key), do: nil

  defp evaluation_provider_preferences(opts) do
    provider_preferences =
      opts
      |> Keyword.get(:provider_options, [])
      |> option_value(:openrouter_provider)

    case provider_preferences do
      nil ->
        {:ok, nil}

      preferences when is_map(preferences) ->
        {:ok, preferences}

      preferences ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "provider_options[:openrouter_provider] must be a map, got: #{inspect(preferences)}"
         )}
    end
  end

  defp add_openrouter_specific_options(body, request_options) do
    openrouter_options = [:logit_bias, :n]

    Enum.reduce(openrouter_options, body, fn key, acc ->
      maybe_put(acc, key, request_options[key])
    end)
  end

  defp add_stream_options(body, request_options) do
    if request_options[:stream] do
      maybe_put(body, :stream_options, %{include_usage: true})
    else
      body
    end
  end

  defp translate_tool_choice_format(body) do
    {tool_choice, body_key} =
      cond do
        Map.has_key?(body, :tool_choice) -> {Map.get(body, :tool_choice), :tool_choice}
        Map.has_key?(body, "tool_choice") -> {Map.get(body, "tool_choice"), "tool_choice"}
        true -> {nil, nil}
      end

    case normalize_tool_choice(tool_choice) do
      nil -> if body_key, do: Map.delete(body, body_key), else: body
      normalized -> if body_key, do: Map.put(body, body_key, normalized), else: body
    end
  end

  defp normalize_tool_choice(nil), do: nil
  defp normalize_tool_choice(:auto), do: nil
  defp normalize_tool_choice("auto"), do: nil
  defp normalize_tool_choice(:none), do: "none"
  defp normalize_tool_choice(:required), do: "required"

  defp normalize_tool_choice({:tool, name}) when is_binary(name),
    do: %{type: "function", function: %{name: name}}

  defp normalize_tool_choice(%{type: "tool", name: name}) when is_binary(name),
    do: %{type: "function", function: %{name: name}}

  defp normalize_tool_choice(%{"type" => "tool", "name" => name}) when is_binary(name),
    do: %{"type" => "function", "function" => %{"name" => name}}

  defp normalize_tool_choice(choice), do: choice

  defp maybe_add_attribution_headers(request, opts) do
    referer = opts[:app_referer] || option_value(opts[:provider_options], :app_referer)
    title = opts[:app_title] || option_value(opts[:provider_options], :app_title)

    request =
      case referer do
        referer when is_binary(referer) ->
          Request.put_header(request, "http-referer", referer)

        _ ->
          request
      end

    case title do
      title when is_binary(title) ->
        Request.put_header(request, "x-title", title)

      _ ->
        request
    end
  end

  defp normalize_http_options(opts) do
    {:ok, Options.normalize_http_options!(opts)}
  rescue
    error in [Parameter] -> {:error, error}
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)

    case operation do
      :evaluate -> decode_evaluation_response(req, resp)
      _ -> decode_chat_response(req, resp)
    end
  end

  defp decode_evaluation_response(_req, %HTTPResponse{status: status} = resp)
       when status in 200..299 do
    body = ensure_parsed_body(resp.body)

    case EvaluationCodec.decode_response(body, :openrouter) do
      {:ok, result} ->
        {:ok, result}

      :error ->
        {:error,
         ReqLLM.HTTPErrorMapping.api_response(
           "Invalid OpenRouter evaluation response",
           status,
           body
         )}
    end
  end

  defp decode_evaluation_response(_req, %HTTPResponse{status: status} = resp) do
    {:error,
     ReqLLM.HTTPErrorMapping.api_response(
       "OpenRouter evaluation failed",
       status,
       ensure_parsed_body(resp.body),
       headers: HTTPResponse.take_headers(resp, ["retry-after"])
     )}
  end

  defp decode_chat_response(req, %HTTPResponse{status: status} = resp)
       when status in 200..299 do
    body = ensure_parsed_body(resp.body)

    reasoning_details =
      OpenAICompatReasoning.extract_reasoning_details(body,
        normalize: &ReasoningDetails.from_openai_compatible(&1, :openrouter, &2, "openrouter-v1")
      )

    body_with_tool_calls = OpenAICompatReasoning.apply_deepseek_tool_calls(body)

    case ReqLLM.Provider.Defaults.default_decode_response(
           req,
           %{resp | body: body_with_tool_calls}
         ) do
      {:ok, decoded} ->
        {:ok, OpenAICompatReasoning.attach_to_response(decoded, reasoning_details)}

      {:error, _reason} = error ->
        error
    end
  end

  defp decode_chat_response(req, resp) do
    ReqLLM.Provider.Defaults.default_decode_response(req, resp)
  end

  defp encode_single_reasoning_detail(%ReasoningDetails{provider: :openrouter} = detail) do
    detail
    |> ReasoningDetails.to_openai_compatible()
    |> Map.put_new("type", "reasoning.text")
  end

  defp encode_single_reasoning_detail(%ReasoningDetails{provider: provider}) do
    Logger.debug("Skipping non-OpenRouter reasoning detail from provider: #{inspect(provider)}")
    nil
  end

  defp encode_single_reasoning_detail(%{"provider" => "openrouter"} = decoded_struct) do
    decoded_struct
    |> openrouter_reasoning_detail_to_wire()
    |> Map.put_new("type", "reasoning.text")
  end

  defp encode_single_reasoning_detail(%{"provider" => provider}) when is_binary(provider) do
    Logger.debug("Skipping non-OpenRouter reasoning detail from provider: #{provider}")
    nil
  end

  defp encode_single_reasoning_detail(%{"type" => _} = raw_map) do
    raw_map
  end

  defp encode_single_reasoning_detail(_), do: nil

  defp openrouter_reasoning_detail_to_wire(detail) do
    detail
    |> Map.get("provider_data", %{})
    |> ensure_map()
    |> put_wire_field("text", detail["text"])
    |> put_wire_field("signature", detail["signature"])
    |> put_wire_field("signature_encrypted", encrypted_signature?(detail))
    |> put_wire_field("format", detail["format"])
    |> put_wire_field("index", detail["index"])
  end

  defp encrypted_signature?(%{"encrypted?" => true}), do: true
  defp encrypted_signature?(%{"encrypted" => true}), do: true
  defp encrypted_signature?(_detail), do: nil

  defp put_wire_field(map, _key, nil), do: map
  defp put_wire_field(map, _key, ""), do: map
  defp put_wire_field(map, key, value), do: Map.put(map, key, value)

  defp ensure_map(map) when is_map(map), do: map
  defp ensure_map(_), do: %{}

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :openai_effort

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, openai_reasoning: :openai_effort)

  @doc false
  @spec resolved_reasoning_advisory_rules() :: ReqLLM.Provider.Reasoning.advisory_rules()
  def resolved_reasoning_advisory_rules, do: [budget: {:effort_controls, "OpenRouter"}]

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:transcription]
end
