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

      defoverridable prepare_request: 4,
                     build_body: 4,
                     decode_response: 2,
                     extract_usage: 2,
                     translate_options: 3,
                     decode_stream_event: 2
    end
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
