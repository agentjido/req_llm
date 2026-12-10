defmodule ReqLLM.Providers.GoogleVertex do
  @moduledoc """
  Google Vertex AI provider implementation.

  Supports Vertex AI's unified API for accessing multiple AI models including:
  - Anthropic Claude models (claude-haiku-4-5, claude-sonnet-4-5, claude-opus-4-1)
  - Google Gemini models (gemini-2.0-flash, gemini-2.5-flash, gemini-2.5-pro)
  - Mistral AI models (mistral-medium-3, mistral-small-2503, codestral-2)
  - Third-party MaaS models via OpenAI-compatible format:
    - GLM models (zai-org/glm-4.7-maas)
    - OpenAI OSS models (openai/gpt-oss-120b-maas, openai/gpt-oss-20b-maas)
  - And more as Google adds them

  ## Authentication

  Vertex AI uses Google Cloud OAuth2 authentication. Application Default
  Credentials (ADC) are used by default.

  ### Application Default Credentials (Recommended)

      gcloud auth application-default login
      export GOOGLE_CLOUD_PROJECT="your-project-id"
      export GOOGLE_CLOUD_REGION="us-central1"

  `GOOGLE_APPLICATION_CREDENTIALS` can also point to any ADC credential file
  supported by the Google auth library.

  ### Service Account

      # File path in options
      ReqLLM.generate_text(
        "google-vertex:claude-haiku-4-5@20251001",
        "Hello",
        provider_options: [
          service_account_json: "/path/to/service-account.json",
          project_id: "your-project-id",
          region: "us-central1"
        ]
      )

      # Option 3: JSON string directly (no file needed)
      ReqLLM.generate_text(
        "google-vertex:claude-haiku-4-5@20251001",
        "Hello",
        provider_options: [
          service_account_json: ~s({"client_email": "...", "private_key": "..."}),
          project_id: "your-project-id"
        ]
      )

      # Option 4: Pre-parsed map
      ReqLLM.generate_text(
        "google-vertex:claude-haiku-4-5@20251001",
        "Hello",
        provider_options: [
          service_account_json: %{"client_email" => "...", "private_key" => "..."},
          project_id: "your-project-id"
        ]
      )

      # Option 5: Application config
      config :req_llm, :google_vertex,
        service_account_json: "/path/to/service-account.json",
        project_id: "your-project-id",
        region: "us-central1"

  ### Access Token

      ReqLLM.generate_text(
        "google-vertex:gemini-2.5-flash",
        "Hello from Vertex",
        provider_options: [
          access_token: "your-access-token",
          project_id: "your-project-id",
          region: "us-central1"
        ]
      )

  ## Examples

      # Simple text generation with Claude on Vertex
      {:ok, response} = ReqLLM.generate_text(
        "google-vertex:claude-haiku-4-5@20251001",
        "Hello!"
      )

      # Streaming
      {:ok, response} = ReqLLM.stream_text(
        "google-vertex:claude-haiku-4-5@20251001",
        "Tell me a story"
      )

  ## Extending for New Models

  To add support for a new model family:

  1. Add the model family to `@model_families`
  2. Implement the formatter module (e.g., `ReqLLM.Providers.GoogleVertex.Gemini`)
  3. The formatter needs:
     - `format_request/3` - Convert ReqLLM context to provider format
     - `parse_response/2` - Convert provider response to ReqLLM format
     - `extract_usage/2` - Extract usage information
  """

  use ReqLLM.Provider,
    id: :google_vertex,
    default_base_url: "https://{region}-aiplatform.googleapis.com",
    default_env_key: "GOOGLE_APPLICATION_CREDENTIALS"

  import ReqLLM.Provider.Utils, only: [presence: 1, present_env: 1]

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Google

  require Logger

  @gemini_option_keys [
    :google_safety_settings,
    :google_candidate_count,
    :google_thinking_budget,
    :google_thinking_level,
    :google_grounding,
    :google_url_context,
    :cached_content
  ]

  @vertex_provider_schema [
    service_account_json: [
      type: {:or, [:string, :map]},
      doc: "Explicit service account credentials: file path, JSON string, or pre-parsed map"
    ],
    access_token: [
      type: :string,
      doc:
        "Pre-existing OAuth2 access token (bypasses service account authentication and token caching)"
    ],
    project_id: [
      type: :string,
      doc: "Google Cloud project ID (can also use GOOGLE_CLOUD_PROJECT env var)"
    ],
    region: [
      type: :string,
      default: "global",
      doc: "Google Cloud region where Vertex AI is available (default 'global' for newest models)"
    ],
    additional_model_request_fields: [
      type: :map,
      doc:
        "Additional model-specific request fields (e.g., thinking config for extended thinking support)"
    ],
    anthropic_prompt_cache: [
      type: :boolean,
      doc: "Enable Anthropic prompt caching for Claude models on Vertex"
    ],
    anthropic_prompt_cache_ttl: [
      type: :string,
      doc: "TTL for cache (\"1h\" for one hour; omit for default ~5m)"
    ],
    anthropic_cache_messages: [
      type: {:or, [:boolean, :integer]},
      doc: """
      Add cache breakpoint at a message position (requires anthropic_prompt_cache: true).
      - `-1` or `true` - last message
      - `-2` - second-to-last, `-3` - third-to-last, etc.
      - `0` - first message, `1` - second, etc.
      """
    ],
    anthropic_structured_output_mode: [
      type: {:in, [:auto, :json_schema]},
      default: :auto,
      doc: """
      Structured output strategy for Claude `:object` generation:
      - `:auto` (default) - best-effort tool calling
      - `:json_schema` - grammar-constrained decoding via `output_config.format`

      `:json_schema` requires the `structured_outputs` partner-model feature to be
      allow-listed by the GCP org policy (`constraints/vertexai.allowedPartnerModelFeatures`),
      otherwise the request is rejected with HTTP 400 `FAILED_PRECONDITION`.
      """
    ],
    dimensions: [
      type: :pos_integer,
      doc: "Number of dimensions for the embedding vector (model-dependent, e.g. 768, 1536, 3072)"
    ],
    task_type: [
      type: :string,
      doc:
        "Task type for embedding (e.g., RETRIEVAL_QUERY, RETRIEVAL_DOCUMENT, SEMANTIC_SIMILARITY). Text-only embedding models only: gemini-embedding-2 takes task instructions in the input text instead"
    ],
    document_ocr: [
      type: :boolean,
      doc: "Gemini embedding models: whether to run OCR on document inputs before embedding"
    ],
    audio_track_extraction: [
      type: :boolean,
      doc: "Gemini embedding models: whether to embed the audio track of video inputs"
    ],
    response_format: [
      type: :map,
      doc:
        "Response format constraint (e.g., %{type: \"json_object\"}) for OpenAI-compatible MaaS models"
    ],
    labels: [
      type: {:map, :string, :string},
      doc:
        "Custom metadata labels for the request as key-value string pairs. Used for billing and reporting."
    ]
  ]

  @provider_schema @vertex_provider_schema ++
                     Keyword.take(Google.provider_schema().schema, @gemini_option_keys)

  @default_region "global"
  @vertex_base_url_global "https://aiplatform.googleapis.com"
  @vertex_base_url_regional "https://{region}-aiplatform.googleapis.com"

  # Vertex AI multi-region endpoints use host to match jurisdictional boundaries
  # https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/locations
  @vertex_base_url_multi_region "https://aiplatform.{region}.rep.googleapis.com"
  @multi_region_locations ~w(us eu)

  # Model family to formatter module mapping
  @model_families %{
    "claude" => ReqLLM.Providers.GoogleVertex.Anthropic,
    "gemini" => ReqLLM.Providers.GoogleVertex.Gemini,
    "mistral" => ReqLLM.Providers.GoogleVertex.OpenAICompat,
    "openai_compat" => ReqLLM.Providers.GoogleVertex.OpenAICompat
  }

  @impl ReqLLM.Provider
  def prepare_request(:chat, model_input, input, opts) do
    do_prepare_request(model_input, input, opts)
  end

  @impl ReqLLM.Provider
  def prepare_request(:object, model_input, input, opts) do
    opts_with_operation = Keyword.put(opts, :operation, :object)
    do_prepare_request(model_input, input, opts_with_operation)
  end

  @impl ReqLLM.Provider
  def prepare_request(:ocr, model_input, document_binary, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         :ok <- validate_ocr_model(model) do
      {gcp_creds, other_opts} = extract_gcp_credentials(opts)
      validate_gcp_credentials!(gcp_creds)

      region = gcp_creds[:region] || @default_region
      project_id = gcp_creds[:project_id]
      model_id = model.provider_model_id || model.id
      model_family = get_model_family(model)

      body = ReqLLM.OCR.build_ocr_body(model_id, document_binary, other_opts)

      telemetry_opts =
        other_opts
        |> Keyword.take([
          :document_type,
          :include_images,
          :max_retries,
          :telemetry,
          :total_timeout
        ])
        |> Keyword.put(:ocr_document_bytes, byte_size(document_binary))
        |> Keyword.put(
          :ocr_document_type,
          Keyword.get(other_opts, :document_type, "application/pdf")
        )
        |> Keyword.put(:ocr_include_images, Keyword.get(other_opts, :include_images, true))
        |> Keyword.put(:ocr_page_count, ocr_page_count(other_opts))

      request_opts = Keyword.put(other_opts, :telemetry_original_opts, telemetry_opts)

      base_url = build_base_url(region)
      path = build_model_path(model_family, model_id, project_id, region)
      url = "#{base_url}#{path}"

      http_opts = Keyword.get(other_opts, :req_http_options, [])

      request =
        Req.new(
          [
            url: url,
            method: :post,
            json: body,
            receive_timeout: 120_000,
            headers: [{"content-type", "application/json"}]
          ] ++ http_opts
        )
        |> Req.Request.register_options([:operation])
        |> Req.Request.merge_options(operation: :ocr)
        |> Req.Request.put_private(:gcp_credentials, gcp_creds)
        |> Req.Request.put_private(:model, model)
        |> attach_ocr(model, gcp_creds, request_opts)

      {:ok, request}
    end
  end

  @impl ReqLLM.Provider
  def prepare_request(:embedding, model_input, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         {gcp_creds, other_opts} = extract_gcp_credentials(opts),
         _ = validate_gcp_credentials!(gcp_creds),
         {:ok, method, body} <- build_embedding_body(model, text, other_opts) do
      region = gcp_creds[:region] || @default_region
      project_id = gcp_creds[:project_id]
      model_id = model.provider_model_id || model.id

      base_url = build_base_url(region)
      path = build_embedding_path(model_id, project_id, region, method)
      url = "#{base_url}#{path}"

      http_opts = Keyword.get(other_opts, :req_http_options, [])

      request =
        Req.new(
          [
            url: url,
            method: :post,
            json: body,
            receive_timeout: 60_000,
            headers: [{"content-type", "application/json"}]
          ] ++ http_opts
        )
        |> Req.Request.register_options([:operation, :text])
        |> Req.Request.merge_options(operation: :embedding, text: text)
        |> Req.Request.put_private(:gcp_credentials, gcp_creds)
        |> Req.Request.put_private(:model, model)
        |> attach_embedding(model, gcp_creds, Keyword.put(other_opts, :text, text))

      {:ok, request}
    end
  end

  defp do_prepare_request(model_input, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         {:ok, context} <- ReqLLM.Context.normalize(input, opts),
         :ok <- validate_no_prefill(model, context) do
      # Process and validate options
      operation = opts[:operation] || :chat

      {gcp_creds, other_opts, model_family, formatter} =
        process_and_validate_opts(opts, model, operation)

      # Add context to opts so it can be stored in request.options
      other_opts = Keyword.put(other_opts, :context, context)

      context =
        ReqLLM.ToolCallIdCompat.apply_context(__MODULE__, operation, model, context, other_opts)

      other_opts = Keyword.put(other_opts, :context, context)

      formatter_opts = Keyword.put(other_opts, :provider_model, model)

      body =
        formatter.format_request(model.provider_model_id || model.id, context, formatter_opts)

      # Build Vertex AI endpoint URL
      region = gcp_creds[:region] || @default_region
      project_id = gcp_creds[:project_id]

      # Vertex AI URL structure depends on model family
      path =
        build_model_path(model_family, model.provider_model_id || model.id, project_id, region)

      base_url = build_base_url(region)
      url = "#{base_url}#{path}"

      # Reasoning models with extended thinking need longer timeouts
      http_opts = Keyword.get(other_opts, :req_http_options, [])

      default_timeout =
        if ModelHelpers.reasoning_enabled?(model) do
          180_000
        else
          60_000
        end

      # Create request
      request =
        Req.new(
          [
            url: url,
            method: :post,
            json: body,
            receive_timeout: Keyword.get(other_opts, :receive_timeout, default_timeout),
            headers: [
              {"content-type", "application/json"}
            ]
          ] ++ http_opts
        )
        |> Req.Request.register_options([:context, :operation, :model_family])
        |> Req.Request.merge_options(
          Keyword.take(other_opts, [:context, :operation]) ++ [model_family: model_family]
        )
        |> Req.Request.put_private(:gcp_credentials, gcp_creds)
        |> Req.Request.put_private(:model, model)
        |> Req.Request.put_private(:formatter, formatter)
        |> attach(model, other_opts)

      {:ok, request}
    end
  end

  defp validate_no_prefill(model, context) do
    case get_model_family(model) do
      "gemini" -> ReqLLM.Providers.Google.validate_no_prefill(model, context)
      _ -> :ok
    end
  end

  @impl ReqLLM.Provider
  def attach(request, model, opts) do
    # Get GCP credentials - store them for lazy auth in request step
    gcp_creds = Req.Request.get_private(request, :gcp_credentials)

    request
    |> Req.Request.merge_options(ReqLLM.Provider.Defaults.finch_option(request))
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(opts)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, opts)
    |> put_gcp_auth(gcp_creds)
  end

  # Attach GCP OAuth2 authentication as a request step
  # This runs AFTER Fixture.maybe_attach so replay mode can intercept before auth
  defp put_gcp_auth(request, gcp_creds) do
    Req.Request.append_request_steps(request,
      gcp_vertex_auth: fn req ->
        Logger.debug("Getting GCP access token for Vertex AI")

        case fetch_access_token(gcp_creds) do
          {:ok, access_token} ->
            Logger.debug("Successfully obtained GCP access token")
            Req.Request.put_header(req, "authorization", "Bearer #{access_token}")

          {:error, reason} ->
            Logger.error("Failed to get GCP access token: #{inspect(reason)}")
            raise "Failed to get GCP access token: #{inspect(reason)}"
        end
      end
    )
  end

  defp attach_ocr(request, model, gcp_creds, opts) do
    request
    |> Req.Request.merge_options(ReqLLM.Provider.Defaults.finch_option(request))
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(opts)
    |> Req.Request.append_response_steps(ocr_classify_failure: &classify_ocr_failure/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, opts)
    |> put_gcp_auth(gcp_creds)
  end

  defp ocr_page_count(opts) do
    case Keyword.get(opts, :pages) do
      pages when is_list(pages) -> length(pages)
      _ -> nil
    end
  end

  defp classify_ocr_failure({request, %Req.Response{status: status} = response})
       when status not in 200..299 do
    req_llm =
      response.private
      |> Map.get(:req_llm, %{})
      |> Map.put(:failure_classification, %{
        operation: :ocr,
        kind: :provider_http,
        status: status
      })

    {request, %{response | private: Map.put(response.private, :req_llm, req_llm)}}
  end

  defp classify_ocr_failure(request_response), do: request_response

  defp attach_embedding(request, model, gcp_creds, opts) do
    request
    |> Req.Request.merge_options(ReqLLM.Provider.Defaults.finch_option(request))
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(opts)
    |> ReqLLM.Step.Usage.attach(model)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_embedding_response/1)
    |> ReqLLM.Step.Telemetry.attach(model, opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, opts)
    |> put_gcp_auth(gcp_creds)
  end

  @doc """
  Returns whether `model` embeds `ReqLLM.Message.ContentPart` inputs (images,
  audio, video, documents and text parts) and inputs made of several parts.

  Every Gemini embedding model uses `embedContent` (and `batchEmbedContents`
  for a list of inputs), but `gemini-embedding-001` and the experimental
  Gemini embedding models embed text only, as in Google's own SDK, and like
  older text models such as `text-embedding-005`, which keep the `predict`
  endpoint, they take plain strings only.
  """
  @impl ReqLLM.Provider
  def multimodal_embedding?(%LLMDB.Model{} = model) do
    id = embedding_model_id(model)

    String.contains?(id, "gemini") and
      not String.starts_with?(id, ["gemini-embedding-001", "gemini-embedding-exp"])
  end

  defp embed_content_model?(model), do: String.contains?(embedding_model_id(model), "gemini")

  defp embedding_model_id(model), do: model.provider_model_id || model.id

  defp build_embedding_body(model, input, opts) do
    cond do
      multimodal_embedding?(model) ->
        build_embed_content_body(input, opts)

      embed_content_model?(model) ->
        with :ok <- validate_plain_strings(model, input),
             do: build_embed_content_body(input, opts)

      true ->
        with :ok <- validate_plain_strings(model, input),
             do: {:ok, "predict", predict_body(List.wrap(input), opts)}
    end
  end

  defp validate_plain_strings(model, input) do
    if input |> List.wrap() |> Enum.all?(&is_binary/1) do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "model: #{LLMDB.Model.spec(model)} embeds plain strings only; use a multimodal Gemini embedding model such as gemini-embedding-2 for content parts or inputs made of several parts"
       )}
    end
  end

  defp predict_body(texts, opts) do
    task_type = embedding_option(opts, :task_type)

    instances =
      Enum.map(texts, fn t ->
        instance = %{"content" => t}
        if task_type, do: Map.put(instance, "task_type", task_type), else: instance
      end)

    body = %{"instances" => instances}

    case embedding_option(opts, :dimensions) do
      nil -> body
      dims -> Map.put(body, "parameters", %{"outputDimensionality" => dims})
    end
  end

  defp build_embed_content_body(inputs, opts) when is_list(inputs) do
    config = embed_content_config(opts)

    with {:ok, contents} <- encode_all(inputs, &encode_embedding_content/1) do
      {:ok, "batchEmbedContents",
       %{"requests" => Enum.map(contents, &embed_content_request(&1, config))}}
    end
  end

  defp build_embed_content_body(input, opts) do
    with {:ok, content} <- encode_embedding_content(input) do
      {:ok, "embedContent", embed_content_request(content, embed_content_config(opts))}
    end
  end

  defp embed_content_request(content, config) when map_size(config) == 0,
    do: %{"content" => content}

  defp embed_content_request(content, config),
    do: %{"content" => content, "embedContentConfig" => config}

  defp embed_content_config(opts) do
    [
      {"outputDimensionality", embedding_option(opts, :dimensions)},
      {"taskType", embedding_option(opts, :task_type)},
      {"documentOcr", embedding_option(opts, :document_ocr)},
      {"audioTrackExtraction", embedding_option(opts, :audio_track_extraction)}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp embedding_option(opts, key) do
    case Keyword.get(opts, key) do
      nil -> get_in(opts, [:provider_options, key])
      value -> value
    end
  end

  defp encode_embedding_content(parts) when is_list(parts) do
    with {:ok, encoded} <- encode_all(parts, &encode_embedding_part/1) do
      {:ok, %{"parts" => encoded}}
    end
  end

  defp encode_embedding_content(part) do
    with {:ok, encoded} <- encode_embedding_part(part) do
      {:ok, %{"parts" => [encoded]}}
    end
  end

  defp encode_embedding_part(text) when is_binary(text), do: {:ok, %{"text" => text}}

  defp encode_embedding_part(%ContentPart{type: :text, text: text}) when is_binary(text),
    do: {:ok, %{"text" => text}}

  defp encode_embedding_part(%ContentPart{type: type, data: data, media_type: media_type})
       when type in [:image, :file] and is_binary(data) and is_binary(media_type) do
    {:ok, inline_data_part(media_type, Base.encode64(data))}
  end

  defp encode_embedding_part(%ContentPart{type: type, data: data} = part)
       when type in [:image, :file] and is_binary(data),
       do: unsupported_embedding_part(part, "it has no media type")

  defp encode_embedding_part(%ContentPart{type: :file, file_id: uri} = part)
       when is_binary(uri) do
    with :ok <- ReqLLM.ProviderFileReference.validate(part, :google_vertex),
         do: file_data_part(part, uri)
  end

  defp encode_embedding_part(%ContentPart{type: type, url: url} = part)
       when type in [:image_url, :video_url] and is_binary(url) do
    # URI schemes are case-insensitive.
    if Regex.match?(~r/\A[\x00-\x20]*data:/i, url),
      do: inline_data_url_part(part, url),
      else: file_data_part(part, url)
  end

  defp encode_embedding_part(%ContentPart{} = part),
    do: unsupported_embedding_part(part, "it has no text, data, URL or file ID to send")

  defp encode_embedding_part(other) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "inputs: expected a string or a ContentPart, got: #{inspect(other, limit: 5)}"
     )}
  end

  defp unsupported_embedding_part(%ContentPart{type: type}, reason) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "inputs: cannot embed a #{inspect(type)} content part because #{reason}"
     )}
  end

  defp inline_data_url_part(part, url) do
    case Regex.run(~r/\A[\x00-\x20]*data:([^;,]+)(?:;[^,]*)?;base64,(.*)\z/is, url) do
      [_, media_type, data] ->
        {:ok, inline_data_part(media_type, data)}

      _ ->
        unsupported_embedding_part(part, "its data URL is not base64-encoded")
    end
  end

  defp inline_data_part(media_type, base64_data),
    do: %{"inlineData" => %{"mimeType" => media_type, "data" => base64_data}}

  # Google requires a MIME type with every file reference.
  defp file_data_part(part, uri) do
    case part.media_type || mime_type_from_uri(uri) do
      nil ->
        unsupported_embedding_part(
          part,
          "its media type cannot be inferred from its URL; set the part's media_type"
        )

      media_type ->
        {:ok, %{"fileData" => %{"fileUri" => uri, "mimeType" => media_type}}}
    end
  end

  defp mime_type_from_uri(uri) do
    case MIME.from_path(URI.parse(uri).path || "") do
      "application/octet-stream" -> nil
      media_type -> media_type
    end
  end

  defp encode_all(items, encode) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case encode.(item) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, encoded} -> {:ok, Enum.reverse(encoded)}
      error -> error
    end
  end

  defp build_embedding_path(model_id, project_id, region, method) do
    "/v1/projects/#{project_id}/locations/#{region}/publishers/google/models/#{model_id}:#{method}"
  end

  @doc false
  def decode_embedding_response({request, %Req.Response{status: status} = response})
      when status in 200..299 do
    body =
      case response.body do
        b when is_binary(b) -> Jason.decode!(b)
        b when is_map(b) -> b
      end

    case normalize_vertex_embedding_response(body, request.options[:text]) do
      {:ok, normalized} ->
        {request, %{response | body: normalized}}

      {:error, reason} ->
        {request,
         ReqLLM.Error.API.Response.exception(
           reason: reason,
           status: status,
           response_body: body
         )}
    end
  end

  def decode_embedding_response({request, response}), do: {request, response}

  defp normalize_vertex_embedding_response(%{"predictions" => predictions}, _input)
       when is_list(predictions) do
    embedding_data(predictions, &get_in(&1, ["embeddings", "values"]))
  end

  defp normalize_vertex_embedding_response(%{"embedding" => embedding}, _input) do
    embedding_data([embedding], &get_in(&1, ["values"]))
  end

  defp normalize_vertex_embedding_response(%{"embeddings" => embeddings}, inputs)
       when is_list(embeddings) and is_list(inputs) and length(embeddings) != length(inputs) do
    {:error,
     "Google Vertex embedding count mismatch: expected #{length(inputs)}, got #{length(embeddings)}"}
  end

  defp normalize_vertex_embedding_response(%{"embeddings" => embeddings}, _input)
       when is_list(embeddings) do
    embedding_data(embeddings, &get_in(&1, ["values"]))
  end

  defp normalize_vertex_embedding_response(other, _input), do: {:ok, other}

  defp embedding_data(entries, values) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, data} ->
      case if(is_map(entry), do: values.(entry)) do
        [_ | _] = vector ->
          {:cont, {:ok, [%{"index" => index, "embedding" => vector} | data]}}

        _missing ->
          {:halt, {:error, "Google Vertex embedding response has no vector at index #{index}"}}
      end
    end)
    |> case do
      {:ok, data} -> {:ok, %{"data" => Enum.reverse(data)}}
      error -> error
    end
  end

  defp fetch_access_token(%{access_token: token})
       when is_binary(token) and byte_size(token) > 0 do
    {:ok, token}
  end

  defp fetch_access_token(%{auth_source: auth_source}) when not is_nil(auth_source) do
    ReqLLM.Providers.GoogleVertex.TokenCache.get_or_refresh(auth_source)
  end

  defp fetch_access_token(_), do: {:error, :missing_credentials}

  # Get model family from model metadata.
  # First tries prefix matching on model ID for backward compatibility,
  # then falls back to extra.family metadata for third-party MaaS models.
  defp get_model_family(%LLMDB.Model{} = model),
    do: classify_model_family(model.provider_model_id || model.id, model)

  defp get_model_family(model) when is_map(model),
    do: classify_model_family(extract_model_id(model), model)

  defp get_model_family(model_id) when is_binary(model_id),
    do: classify_model_family(model_id, %{})

  defp classify_model_family(model_id, model) when is_binary(model_id) do
    model_family(model_id, model) || raise ArgumentError, "Unknown model family for: #{model_id}"
  end

  defp model_family(model_id, model) do
    cond do
      String.starts_with?(model_id, "claude-") -> "claude"
      String.starts_with?(model_id, "gemini-") -> "gemini"
      mistral_model?(model_id) -> "mistral"
      true -> resolve_family_from_metadata(model)
    end
  end

  defp extract_model_id(model) do
    Map.get(model, :provider_model_id) ||
      Map.get(model, :id)
  end

  defp mistral_model?(model_id) do
    String.starts_with?(model_id, "mistral-") or String.starts_with?(model_id, "codestral")
  end

  defp resolve_family_from_metadata(model) do
    extra = model.extra || %{}
    extra_family = extra[:family]

    cond do
      is_binary(extra_family) and String.starts_with?(extra_family, "claude") ->
        "claude"

      is_binary(extra_family) and String.starts_with?(extra_family, "gemini") ->
        "gemini"

      is_binary(extra_family) and
          (String.starts_with?(extra_family, "mistral") or
             String.starts_with?(extra_family, "codestral")) ->
        "mistral"

      is_binary(extra_family) ->
        "openai_compat"

      true ->
        nil
    end
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(%LLMDB.Model{} = model, operation, _opts)
      when operation in [:chat, :object] do
    model_id = model.provider_model_id || model.id

    with true <- is_binary(model_id),
         family when is_binary(family) <- model_family(model_id, model) do
      family |> get_formatter_module() |> formatter_wire_protocol()
    else
      _unclassified -> :provider
    end
  end

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(%LLMDB.Model{} = model) do
    case ReqLLM.Telemetry.Reasoning.hosted_model_family(model) do
      :claude -> :platform_anthropic
      :gemini -> :google_budget
      _ -> :unsupported
    end
  end

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract("gemini", _body), do: :google_budget
  def resolved_request_reasoning_contract("claude", _body), do: :platform_anthropic

  def resolved_request_reasoning_contract(_model_family, body) do
    ReqLLM.Telemetry.Reasoning.body_contract(body,
      google_reasoning: :google_budget,
      anthropic_thinking: :platform_anthropic
    )
  end

  @doc false
  @spec resolved_response_builder(LLMDB.Model.t()) :: module()
  def resolved_response_builder(%LLMDB.Model{} = model) do
    if response_builder_claude_model?(model) do
      ReqLLM.Providers.Anthropic.ResponseBuilder
    else
      ReqLLM.Providers.Google.ResponseBuilder
    end
  end

  @doc false
  @spec resolved_reasoning_advisory_rules() :: ReqLLM.Provider.Reasoning.advisory_rules()
  def resolved_reasoning_advisory_rules, do: [effort: :gemini_thinking_level]

  @doc false
  @spec resolved_ocr_host?() :: true
  def resolved_ocr_host?, do: true

  @doc false
  @spec resolved_availability_requirement((atom() -> term())) :: tuple()
  def resolved_availability_requirement(option) do
    config = Application.get_env(:req_llm, :google_vertex, [])

    service_account_json =
      option.(:service_account_json) ||
        config_value(config, :service_account_json)

    access_token = option.(:access_token) || config_value(config, :access_token)

    project_id =
      option.(:project_id) ||
        config_value(config, :project_id) ||
        System.get_env("GOOGLE_CLOUD_PROJECT")

    {:all,
     [
       {:value, project_id},
       {:any,
        [
          {:value, service_account_json},
          {:value, access_token},
          {:check, &adc_hint_available?/0}
        ]}
     ]}
  end

  @doc false
  @spec resolved_doctor_requirement() :: tuple()
  def resolved_doctor_requirement do
    config = Application.get_env(:req_llm, :google_vertex, [])

    {:all,
     [
       {:any,
        [
          {:value, config_value(config, :project_id)},
          {:value, System.get_env("GOOGLE_CLOUD_PROJECT")}
        ]},
       {:any,
        [
          {:value, config_value(config, :service_account_json)},
          {:value, config_value(config, :access_token)},
          {:check, &ReqLLM.Providers.GoogleVertex.Auth.adc_credentials_present?/0}
        ]}
     ]}
  end

  # Local ADC credentials, or env hints that a GCP metadata server is
  # reachable. Plain GCE VMs and GKE pods set none of these env vars, so
  # this under-reports availability there even though the metadata-server
  # fallback in Auth would succeed at request time — we accept that rather
  # than probing the metadata server over the network here.
  defp adc_hint_available? do
    ReqLLM.Providers.GoogleVertex.Auth.adc_credentials_present?() or
      present_env("GCE_METADATA_HOST") != nil or
      present_env("K_SERVICE") != nil or
      present_env("GAE_ENV") != nil
  end

  defp response_builder_claude_model?(%LLMDB.Model{} = model) do
    model_id = model.provider_model_id || model.id || ""
    extra = model.extra || %{}
    extra_family = extra[:family]

    String.starts_with?(model_id, "claude-") or
      (is_binary(extra_family) and String.starts_with?(extra_family, "claude"))
  end

  defp formatter_wire_protocol(ReqLLM.Providers.GoogleVertex.Anthropic), do: :anthropic_messages
  defp formatter_wire_protocol(ReqLLM.Providers.GoogleVertex.Gemini), do: :google_gemini
  defp formatter_wire_protocol(ReqLLM.Providers.GoogleVertex.OpenAICompat), do: :openai_chat

  # Get formatter module for model family
  defp get_formatter_module(model_family) do
    case Map.fetch(@model_families, model_family) do
      {:ok, module} ->
        module

      :error ->
        raise ArgumentError, """
        No formatter implemented for model family: #{model_family}
        Currently supported: #{Map.keys(@model_families) |> Enum.join(", ")}
        """
    end
  end

  # Get formatter module for model (combines model_family + formatter lookup)
  defp get_formatter(%LLMDB.Model{} = model) do
    model
    |> get_model_family()
    |> get_formatter_module()
  end

  # Build the model path for Vertex AI
  defp build_model_path("claude", model_id, project_id, region) do
    # Anthropic models on Vertex use the publishers/anthropic path
    "/v1/projects/#{project_id}/locations/#{region}/publishers/anthropic/models/#{model_id}:rawPredict"
  end

  defp build_model_path("gemini", model_id, project_id, region) do
    # Gemini models on Vertex use the publishers/google path
    "/v1/projects/#{project_id}/locations/#{region}/publishers/google/models/#{model_id}:generateContent"
  end

  defp build_model_path("mistral", model_id, project_id, region) do
    # Mistral AI models on Vertex use the publishers/mistralai path with rawPredict
    "/v1/projects/#{project_id}/locations/#{region}/publishers/mistralai/models/#{model_id}:rawPredict"
  end

  defp build_model_path("openai_compat", _model_id, project_id, region) do
    "/v1/projects/#{project_id}/locations/#{region}/endpoints/openapi/chat/completions"
  end

  defp build_model_path(family, _model_id, _project_id, _region) do
    raise ArgumentError, "No model path builder for Vertex AI model family: #{family}"
  end

  # Build base URL based on region/location.
  #
  #   * "global"        -> the global endpoint
  #   * "us" / "eu"     -> the multi-region endpoints
  #   * any other value -> a specific regional endpoint (e.g. "us-east5")
  defp build_base_url("global"), do: @vertex_base_url_global

  defp build_base_url(region) when region in @multi_region_locations do
    String.replace(@vertex_base_url_multi_region, "{region}", region)
  end

  defp build_base_url(region) do
    String.replace(@vertex_base_url_regional, "{region}", region)
  end

  # Process and validate options (shared between do_prepare_request and attach_stream)
  defp process_and_validate_opts(opts, model, operation) do
    # Extract and validate GCP credentials
    {gcp_creds, other_opts} = extract_gcp_credentials(opts)
    validate_gcp_credentials!(gcp_creds)

    # Extract Req HTTP options before validation (they'll be re-added later)
    {req_opts, other_opts} =
      Keyword.split(other_opts, [:json, :retry, :max_retries, :retry_log_level])

    # Process options (validates, normalizes, and calls translate_options)
    other_opts =
      case ReqLLM.Provider.Options.process(__MODULE__, operation, model, other_opts) do
        {:ok, processed_opts} -> processed_opts
        {:error, error} -> raise error
      end

    # Merge Req options back
    other_opts = Keyword.merge(other_opts, req_opts)

    # Get model family and formatter
    model_family = get_model_family(model)
    formatter = get_formatter_module(model_family)

    # Clean thinking after translation if incompatible
    other_opts =
      if function_exported?(formatter, :maybe_clean_thinking_after_translation, 2) do
        call_formatter(formatter, :maybe_clean_thinking_after_translation, [other_opts, operation])
      else
        other_opts
      end

    {gcp_creds, other_opts, model_family, formatter}
  end

  # Extract GCP credentials from options.
  # Credentials can be passed at the top level or inside :provider_options.
  # Top-level values take precedence over :provider_options values.
  defp extract_gcp_credentials(opts) do
    gcp_keys = [:service_account_json, :access_token, :project_id, :region]

    # Extract from top-level opts
    {top_creds, other_opts} = Keyword.split(opts, gcp_keys)

    # Also extract from provider_options (users may pass credentials there per docs)
    {provider_creds, remaining_provider_opts} =
      case Keyword.get(other_opts, :provider_options) do
        po when is_list(po) and po != [] ->
          {extracted, rest} = Keyword.split(po, gcp_keys)
          {extracted, rest}

        _ ->
          {[], nil}
      end

    # Update provider_options if we extracted credentials from it
    other_opts =
      case remaining_provider_opts do
        nil -> other_opts
        [] -> Keyword.delete(other_opts, :provider_options)
        rest -> Keyword.put(other_opts, :provider_options, rest)
      end

    config_creds = google_vertex_config()

    merged =
      config_creds
      |> Keyword.merge(provider_creds)
      |> Keyword.merge(top_creds)

    access_token = presence(merged[:access_token])

    service_account_json =
      case merged[:service_account_json] do
        value when is_map(value) -> value
        value -> presence(value)
      end

    creds = %{
      service_account_json: service_account_json,
      project_id: presence(merged[:project_id]) || present_env("GOOGLE_CLOUD_PROJECT"),
      region: presence(merged[:region]) || present_env("GOOGLE_CLOUD_REGION") || "global",
      access_token: access_token,
      auth_source: auth_source(access_token, service_account_json)
    }

    {creds, other_opts}
  end

  defp google_vertex_config do
    config = Application.get_env(:req_llm, :google_vertex, [])

    Enum.reduce([:service_account_json, :access_token, :project_id, :region], [], fn key, acc ->
      case config_value(config, key) do
        nil -> acc
        value -> Keyword.put(acc, key, value)
      end
    end)
  end

  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp config_value(_config, _key), do: nil

  defp validate_gcp_credentials!(creds) do
    if !creds[:project_id] do
      raise ArgumentError, """
      Google Cloud project ID required for Vertex AI.
      Set GOOGLE_CLOUD_PROJECT environment variable, configure :google_vertex, or pass project_id in provider_options.

      Vertex AI authentication uses Application Default Credentials by default.
      Run `gcloud auth application-default login`, set GOOGLE_APPLICATION_CREDENTIALS to an ADC credential file,
      or pass access_token/service_account_json explicitly.
      """
    end

    creds
  end

  defp auth_source(access_token, _service_account_json)
       when is_binary(access_token) and byte_size(access_token) > 0,
       do: nil

  defp auth_source(_access_token, service_account_json)
       when is_binary(service_account_json) or is_map(service_account_json),
       do: {:service_account, service_account_json}

  defp auth_source(_access_token, _service_account_json), do: :adc

  # Decode response
  def decode_response({request, %Req.Response{status: status} = response})
      when status not in 200..299 do
    error =
      ReqLLM.Error.API.Response.exception(
        reason: "Google Vertex API error",
        status: status,
        response_body: response.body
      )

    {request, error}
  end

  def decode_response({request, response}) do
    # Get formatter for this model
    model = Req.Request.get_private(request, :model)
    formatter = get_formatter(model)

    opts =
      [:operation, :context, :provider_options, :anthropic_structured_output_mode]
      |> Enum.reduce([], fn key, acc ->
        case request.options[key] do
          nil -> acc
          value -> Keyword.put(acc, key, value)
        end
      end)

    # Parse response using formatter
    result = formatter.parse_response(response.body, model, opts)

    case result do
      {:ok, parsed} ->
        {request, %{response | body: parsed}}

      {:error, %ReqLLM.Error.API.Request{} = error} ->
        {request, error}

      {:error, reason} ->
        raise "Failed to parse Vertex AI response: #{inspect(reason)}"
    end
  end

  @impl ReqLLM.Provider
  def thinking_constraints do
    # Google Vertex AI requires the same constraints as Bedrock for extended thinking
    # temperature=1.0 and max_tokens > thinking.budget_tokens (4000 for :low effort)
    # See: https://docs.claude.com/en/docs/build-with-claude/extended-thinking
    %{required_temperature: 1.0, min_max_tokens: 4001}
  end

  @impl ReqLLM.Provider
  def extract_usage(body, model) do
    case extract_embedding_usage(body) do
      {:ok, _usage} = usage ->
        usage

      :error ->
        formatter = get_formatter(model)

        if function_exported?(formatter, :extract_usage, 2) do
          call_formatter(formatter, :extract_usage, [body, model])
        else
          {:error, :no_usage_extractor}
        end
    end
  end

  defp extract_embedding_usage(%{"predictions" => predictions}) when is_list(predictions) do
    total_tokens =
      predictions
      |> Enum.map(&get_in(&1, ["embeddings", "statistics", "token_count"]))
      |> Enum.filter(&is_integer/1)
      |> Enum.sum()

    if total_tokens > 0 do
      {:ok, %{input_tokens: total_tokens, output_tokens: 0, total_tokens: total_tokens}}
    else
      :error
    end
  end

  defp extract_embedding_usage(
         %{"usageMetadata" => %{"promptTokenCount" => input} = usage} = body
       )
       when is_integer(input) and
              (is_map_key(body, "embedding") or is_map_key(body, "embeddings")) do
    total = usage["totalTokenCount"]
    total = if is_integer(total), do: total, else: input

    {:ok, %{input_tokens: input, output_tokens: 0, total_tokens: total}}
  end

  defp extract_embedding_usage(_), do: :error

  defp validate_ocr_model(%LLMDB.Model{} = model) do
    if ReqLLM.OCR.ocr_capable_model?(model) do
      :ok
    else
      model_string = LLMDB.Model.spec(model)

      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: "model: #{model_string} does not support OCR operations"
       )}
    end
  end

  def pre_validate_options(operation, model, opts) do
    model_family = get_model_family(model)

    case model_family do
      "gemini" ->
        # Delegate to Google provider for Gemini-specific pre-validation
        # (handles reasoning_effort inside provider_options)
        ReqLLM.Providers.Google.pre_validate_options(operation, model, opts)

      _ ->
        # Delegate to model-specific formatter if it has pre_validate_options
        formatter = get_formatter(model)

        if function_exported?(formatter, :pre_validate_options, 3) do
          call_formatter(formatter, :pre_validate_options, [operation, model, opts])
        else
          {opts, []}
        end
    end
  end

  @impl ReqLLM.Provider
  def translate_options(operation, model, opts) do
    # Delegate to native Anthropic option translation for Anthropic models
    # This ensures we get all Anthropic-specific handling (temperature/top_p conflicts, etc.)
    model_family = get_model_family(model)

    case model_family do
      "claude" ->
        opts = warn_and_strip_response_format(opts, "Claude")
        # Delegate to Anthropic provider for Anthropic-specific option handling
        ReqLLM.Providers.Anthropic.translate_options(operation, model, opts)

      "gemini" ->
        opts = warn_and_strip_response_format(opts, "Gemini")
        # Delegate to Google provider for Gemini-specific option handling
        ReqLLM.Providers.Google.translate_options(operation, model, opts)

      _ ->
        # Other model families (openai_compat): no translation needed
        {opts, []}
    end
  end

  # Called from translate_options where opts are already flattened (no :provider_options key)
  defp warn_and_strip_response_format(opts, family_name) do
    if opts[:response_format] do
      Logger.warning(
        "response_format is not supported for #{family_name} models on Vertex AI. " <>
          "Use generate_object/4 with a schema instead. Ignoring response_format."
      )

      Keyword.delete(opts, :response_format)
    else
      opts
    end
  end

  @impl ReqLLM.Provider
  def tool_call_id_policy(_operation, model, _opts) do
    case get_model_family(model) do
      "claude" ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          enforce_turn_boundary: true
        }

      "gemini" ->
        %{
          mode: :drop,
          drop_function_call_ids: true
        }

      _ ->
        %{mode: :passthrough}
    end
  end

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, _finch_name) do
    with :ok <- validate_no_prefill(model, context) do
      do_attach_stream(model, context, opts)
    end
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Vertex stream request: #{inspect(error)}"
       )}
  end

  defp do_attach_stream(model, context, opts) do
    # Process and validate options
    opts = ReqLLM.Provider.Options.strip_stream_request_options(opts)
    operation = opts[:operation] || :chat

    {gcp_creds, other_opts, model_family, formatter} =
      process_and_validate_opts(opts, model, operation)

    context =
      ReqLLM.ToolCallIdCompat.apply_context(__MODULE__, operation, model, context, other_opts)

    other_opts = Keyword.put(other_opts, :context, context)

    formatter_opts = Keyword.put(other_opts, :provider_model, model)

    body =
      formatter.format_request(
        model.provider_model_id || model.id,
        context,
        Keyword.put(formatter_opts, :stream, true)
      )

    # Build Vertex AI endpoint URL for streaming
    region = gcp_creds[:region] || @default_region
    project_id = gcp_creds[:project_id]

    path =
      build_stream_path(model_family, model.provider_model_id || model.id, project_id, region)

    base_url = build_base_url(region)
    url = "#{base_url}#{path}"

    case fetch_access_token(gcp_creds) do
      {:ok, access_token} ->
        headers = [
          {"Authorization", "Bearer #{access_token}"},
          {"Content-Type", "application/json"},
          {"Accept", "text/event-stream"}
        ]

        finch_request = Finch.build(:post, url, headers, Jason.encode!(body))
        {:ok, finch_request}

      {:error, reason} ->
        {:error,
         ReqLLM.Error.API.Request.exception(
           reason: "Failed to get GCP access token: #{inspect(reason)}"
         )}
    end
  end

  @impl ReqLLM.Provider
  def parse_stream_protocol(chunk, state) do
    ReqLLM.Providers.Google.parse_stream_protocol(chunk, state)
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model) do
    formatter = get_formatter(model)

    if function_exported?(formatter, :decode_stream_event, 2) do
      call_formatter(formatter, :decode_stream_event, [event, model])
    else
      ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model)
    end
  end

  @impl ReqLLM.Provider
  def init_stream_state(model) do
    formatter = get_formatter(model)

    if function_exported?(formatter, :init_stream_state, 0) do
      call_formatter(formatter, :init_stream_state, [])
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state) do
    formatter = get_formatter(model)

    cond do
      function_exported?(formatter, :decode_stream_event, 3) ->
        call_formatter(formatter, :decode_stream_event, [event, model, state])

      function_exported?(formatter, :decode_stream_event, 2) ->
        {call_formatter(formatter, :decode_stream_event, [event, model]), state}

      true ->
        ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model, state)
    end
  end

  @impl ReqLLM.Provider
  def flush_stream_state(model, state) do
    formatter = get_formatter(model)

    cond do
      function_exported?(formatter, :flush_stream_state, 2) ->
        call_formatter(formatter, :flush_stream_state, [model, state])

      function_exported?(formatter, :flush_stream_state, 1) ->
        call_formatter(formatter, :flush_stream_state, [state])

      true ->
        {[], state}
    end
  end

  defp call_formatter(formatter, function, args) do
    apply(formatter, function, args)
  end

  # Build streaming path for model
  defp build_stream_path("claude", model_id, project_id, region) do
    # Use streamRawPredict for streaming
    "/v1/projects/#{project_id}/locations/#{region}/publishers/anthropic/models/#{model_id}:streamRawPredict"
  end

  defp build_stream_path("gemini", model_id, project_id, region) do
    # Use streamGenerateContent for Gemini streaming
    "/v1/projects/#{project_id}/locations/#{region}/publishers/google/models/#{model_id}:streamGenerateContent"
  end

  defp build_stream_path("mistral", model_id, project_id, region) do
    # Mistral AI models on Vertex use streamRawPredict for streaming
    "/v1/projects/#{project_id}/locations/#{region}/publishers/mistralai/models/#{model_id}:streamRawPredict"
  end

  defp build_stream_path("openai_compat", _model_id, project_id, region) do
    "/v1/projects/#{project_id}/locations/#{region}/endpoints/openapi/chat/completions"
  end

  defp build_stream_path(family, _model_id, _project_id, _region) do
    raise ArgumentError, "No stream path builder for Vertex AI model family: #{family}"
  end

  @impl ReqLLM.Provider
  def credential_missing?(%ArgumentError{message: msg}) when is_binary(msg) do
    String.contains?(msg, "Google Cloud credentials required")
  end

  def credential_missing?(_), do: false
end
