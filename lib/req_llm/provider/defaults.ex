defmodule ReqLLM.Provider.Defaults do
  @moduledoc """
  Default implementations for common ReqLLM 2.0 provider callbacks.

  Provides `defoverridable` implementations via `__using__/1` on top of
  `ReqLLM.HTTP.Request` and `ReqLLM.HTTP.Response`, alongside pure runtime
  helpers in `OpenAIEncoder`, `OpenAIDecoder`, `RequestPreparation`, and
  `ResponseDecoder`.
  """

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults.OpenAIDecoder
  alias ReqLLM.Provider.Defaults.OpenAIEncoder
  alias ReqLLM.Provider.Defaults.RequestPreparation
  alias ReqLLM.Provider.Defaults.ResponseDecoder

  @doc """
  Injects default ReqLLM 2.0 `ReqLLM.Provider` implementations (`defoverridable`).
  """
  defmacro __using__(_opts) do
    quote do
      @doc """
      Default implementation of `prepare_request/4` for `:chat`, `:object`,
      `:embedding`, `:transcription`, and `:speech` operations.
      """
      @impl ReqLLM.Provider
      def prepare_request(operation, model_spec, input, opts) do
        ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
      end

      @doc """
      Default implementation of `build_body/4` using OpenAI-compatible JSON shapes.
      """
      @impl ReqLLM.Provider
      def build_body(operation, model, input, opts) do
        ReqLLM.Provider.Defaults.default_build_body(operation, model, input, opts)
      end

      @doc """
      Default implementation of `decode_response/2`.
      """
      @impl ReqLLM.Provider
      def decode_response(request, response) do
        ReqLLM.Provider.Defaults.default_decode_response(request, response)
      end

      @doc """
      Default implementation of `extract_usage/2`.
      """
      @impl ReqLLM.Provider
      def extract_usage(body, model) do
        ReqLLM.Provider.Defaults.default_extract_usage(body, model)
      end

      @doc """
      Default pass-through implementation of `translate_options/3`.
      """
      @impl ReqLLM.Provider
      def translate_options(operation, model, opts) do
        ReqLLM.Provider.Defaults.default_translate_options(operation, model, opts)
      end

      @doc """
      Default SSE stream event decoder using OpenAI-compatible chunk shapes.
      """
      @impl ReqLLM.Provider
      def decode_stream_event(event, model) do
        ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)
      end

      @doc "Builds this provider's streaming Finch request without sending it."
      @impl ReqLLM.Provider
      def attach_stream(model, context, opts, finch_name) do
        ReqLLM.Provider.Defaults.default_attach_stream(
          __MODULE__,
          model,
          context,
          opts,
          finch_name
        )
      end

      unless Module.has_attribute?(__MODULE__, :req_llm_default_stream) do
        Module.register_attribute(__MODULE__, :req_llm_default_stream, persist: true)
        @on_definition {ReqLLM.Provider.Defaults, :track_stream_override}
      end

      @req_llm_default_stream true

      defoverridable attach_stream: 4,
                     prepare_request: 4,
                     build_body: 4,
                     decode_response: 2,
                     extract_usage: 2,
                     translate_options: 3,
                     decode_stream_event: 2
    end
  end

  @doc false
  def track_stream_override(env, :def, :attach_stream, [_, _, _, _], _, _),
    do: Module.put_attribute(env.module, :req_llm_default_stream, false)

  def track_stream_override(_, _, _, _, _, _), do: :ok

  @doc "Returns the prepared Finch request for callers that manage the streaming connection."
  @spec default_attach_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, Finch.Request.t()} | {:error, term()}
  def default_attach_stream(provider, model, context, opts, finch_name) do
    if provider.__info__(:attributes)[:req_llm_default_stream] == [false] do
      with {:ok, request} <-
             ReqLLM.Provider.Adapter.prepare_request(
               provider,
               Keyword.get(opts, :operation, :chat),
               model,
               context,
               Keyword.put(opts, :stream, true)
             ) do
        ReqLLM.HTTP.Client.stream_template(request)
      end
    else
      prepared_stream(provider, model, context, opts, finch_name)
    end
  end

  defp prepared_stream(provider, model, context, opts, finch_name) do
    case ReqLLM.Streaming.FinchClient.build_stream_request(
           {:default, provider},
           model,
           context,
           opts,
           finch_name
         ) do
      {:ok, request, _, _} -> {:ok, request}
      {:error, {_, error}} -> {:error, error}
    end
  end

  @doc "Drops internal V1 options before a provider forwards the HTTP options."
  @spec filter_req_opts(keyword()) :: keyword()
  def filter_req_opts(opts) do
    internal_keys = [
      :api_key,
      :on_unsupported,
      :context,
      :text,
      :operation,
      :receive_timeout,
      :total_timeout,
      :stream_idle_timeout,
      :max_retries,
      :retry_statuses,
      :cache,
      :cache_key,
      :cache_ttl,
      :cache_options,
      :pricing_context,
      :req_http_options,
      :telemetry
    ]

    Keyword.drop(opts, internal_keys)
  end

  @doc "Merges named Finch pools and request settings with defaults."
  @spec merge_finch_options(keyword(), keyword()) :: keyword()
  def merge_finch_options(request_options, defaults \\ []) do
    {finch, request_options} = Keyword.pop(request_options, :finch)
    finch_options = Keyword.merge(defaults, normalize_finch_options(finch))

    Keyword.put(request_options, :finch, finch_options)
  end

  @doc "Merges per-call Finch options with the pool options on a request."
  @spec finch_option(map(), keyword()) :: keyword()
  def finch_option(%{options: request_options}, options \\ []) do
    current_options =
      normalize_finch_options(request_options[:finch])

    [finch: Keyword.merge(current_options, options)]
  end

  defp normalize_finch_options(nil), do: [name: ReqLLM.Application.finch_name()]
  defp normalize_finch_options(name) when is_atom(name), do: [name: name]
  defp normalize_finch_options(options) when is_list(options), do: options

  @doc """
  Fetches API key and extra common option keys.
  """
  @spec fetch_api_key_and_extra_options(module(), LLMDB.Model.t(), keyword()) ::
          {binary(), [atom()]}
  def fetch_api_key_and_extra_options(provider_mod, model, user_opts) do
    api_key = ReqLLM.Keys.get!(model, user_opts)
    {api_key, extra_option_keys(provider_mod)}
  end

  @doc """
  Returns the option names accepted by V1 provider integrations.
  """
  @spec extra_option_keys(module()) :: [atom()]
  def extra_option_keys(provider_mod) do
    [
      :model,
      :compiled_schema,
      :temperature,
      :max_tokens,
      :app_referer,
      :app_title,
      :fixture,
      :api_key,
      :access_token,
      :auth_mode,
      :oauth_file,
      :auth_file,
      :oauth_http_options,
      :provider_options,
      :on_unsupported,
      :n,
      :tools,
      :tool_choice,
      :tool_call_id_compat,
      :cache,
      :cache_key,
      :cache_ttl,
      :cache_options,
      :req_http_options,
      :telemetry,
      :telemetry_original_opts,
      :total_timeout,
      :stream_idle_timeout,
      :retry_statuses,
      :stream,
      :frequency_penalty,
      :system_prompt,
      :json_repair,
      :top_p,
      :top_k,
      :presence_penalty,
      :seed,
      :stop,
      :user,
      :reasoning_effort,
      :reasoning_token_budget,
      :dimensions,
      :encoding_format
    ] ++ provider_mod.supported_provider_options()
  end

  @doc """
  Runtime implementation of `prepare_request/4`.
  """
  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(provider_mod, operation, model_spec, input, opts) do
    RequestPreparation.prepare_request(provider_mod, operation, model_spec, input, opts)
  end

  @doc """
  Prepares a chat completion `ReqLLM.HTTP.Request`.
  """
  @spec prepare_chat_request(module(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_chat_request(provider_mod, model_spec, prompt, opts) do
    RequestPreparation.prepare_chat_request(provider_mod, model_spec, prompt, opts)
  end

  @doc """
  Prepares a tool-calling object generation `ReqLLM.HTTP.Request`.
  """
  @spec prepare_object_request(module(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_object_request(provider_mod, model_spec, prompt, opts) do
    RequestPreparation.prepare_object_request(provider_mod, model_spec, prompt, opts)
  end

  @doc """
  Prepares an object generation request using native `json_schema` `response_format`.
  """
  @spec prepare_json_schema_object_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_json_schema_object_request(provider_mod, model_spec, prompt, opts, options \\ []) do
    RequestPreparation.prepare_json_schema_object_request(
      provider_mod,
      model_spec,
      prompt,
      opts,
      options
    )
  end

  @doc """
  Prepares an embedding generation `ReqLLM.HTTP.Request`.
  """
  @spec prepare_embedding_request(module(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_embedding_request(provider_mod, model_spec, text, opts) do
    RequestPreparation.prepare_embedding_request(provider_mod, model_spec, text, opts)
  end

  @doc """
  Prepares a speech-to-text multipart `ReqLLM.HTTP.Request`.
  """
  @spec prepare_transcription_request(module(), term(), binary(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_transcription_request(provider_mod, model_spec, audio_data, opts) do
    RequestPreparation.prepare_transcription_request(provider_mod, model_spec, audio_data, opts)
  end

  @doc """
  Maps an audio media type to a file extension.
  """
  @spec media_type_to_extension(String.t()) :: String.t()
  def media_type_to_extension(media_type) do
    RequestPreparation.media_type_to_extension(media_type)
  end

  @doc """
  Prepares a text-to-speech `ReqLLM.HTTP.Request`.
  """
  @spec prepare_speech_request(module(), term(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_speech_request(provider_mod, model_spec, text, opts) do
    RequestPreparation.prepare_speech_request(provider_mod, model_spec, text, opts)
  end

  @doc """
  Default OpenAI-compatible JSON request body builder.
  """
  @spec default_build_body(atom(), LLMDB.Model.t(), term(), keyword()) :: map()
  def default_build_body(operation, model, input, opts) do
    OpenAIEncoder.default_build_body(operation, model, input, opts)
  end

  @doc """
  Default OpenAI-compatible HTTP response decoder.
  """
  @spec default_decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, term()} | {:error, Exception.t()}
  def default_decode_response(%Request{} = request, %HTTPResponse{} = response) do
    ResponseDecoder.default_decode_response(request, response)
  end

  @doc """
  Default usage extraction from standard `usage` field.
  """
  @spec default_extract_usage(term(), LLMDB.Model.t() | nil) :: {:ok, map()} | {:error, term()}
  def default_extract_usage(body, _model) when is_map(body) do
    case body do
      %{"usage" => usage} -> {:ok, usage}
      _ -> {:error, :no_usage_found}
    end
  end

  def default_extract_usage(_body, _model), do: {:error, :invalid_body}

  @doc """
  Default pass-through options translation.
  """
  @spec default_translate_options(atom(), LLMDB.Model.t(), keyword()) ::
          {keyword(), [String.t()]}
  def default_translate_options(_operation, _model, opts), do: {opts, []}

  @doc """
  Encodes `ReqLLM.Context` to OpenAI-compatible message format.
  """
  @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t()) :: map()
  def encode_context_to_openai_format(context, model_name) do
    OpenAIEncoder.encode_context_to_openai_format(context, model_name)
  end

  @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t(), keyword()) :: map()
  def encode_context_to_openai_format(%ReqLLM.Context{} = context, model_name, opts) do
    OpenAIEncoder.encode_context_to_openai_format(context, model_name, opts)
  end

  @doc """
  Validates that a context contains only image file attachments.
  """
  @spec validate_image_only_attachments(ReqLLM.Context.t()) :: :ok | {:error, String.t()}
  def validate_image_only_attachments(context) do
    OpenAIEncoder.validate_image_only_attachments(context)
  end

  @doc """
  Decodes an OpenAI-format response map into `%ReqLLM.Response{}`.
  """
  @spec decode_response_body_openai_format(map(), LLMDB.Model.t()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def decode_response_body_openai_format(data, model) when is_map(data) do
    OpenAIDecoder.decode_response_body_openai_format(data, model)
  end

  @doc """
  Default SSE event decoding for OpenAI-compatible providers.
  """
  @spec default_decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def default_decode_stream_event(event, model) do
    OpenAIDecoder.default_decode_stream_event(event, model)
  end

  @doc """
  Normalizes OpenAI annotation maps to the flat Responses API shape.
  """
  @spec normalize_openai_annotations(term()) :: [map()]
  def normalize_openai_annotations(annotations) do
    OpenAIDecoder.normalize_openai_annotations(annotations)
  end

  @doc """
  Builds an OpenAI-compatible chat request body map from model, input, and opts.
  """
  @spec build_openai_chat_body(LLMDB.Model.t(), term(), keyword()) :: map()
  def build_openai_chat_body(%LLMDB.Model{} = model, input, opts \\ []) do
    OpenAIEncoder.build_openai_chat_body(model, input, opts)
  end

  @doc "Derives a provider label from its ID or module name."
  @spec default_display_name(module()) :: String.t()
  def default_display_name(provider) do
    if Code.ensure_loaded?(provider) and function_exported?(provider, :provider_id, 0) do
      provider.provider_id() |> Atom.to_string() |> String.capitalize()
    else
      provider |> Module.split() |> List.last() |> String.replace("Provider", "")
    end
  end
end
