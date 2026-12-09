defmodule ReqLLM.Provider.Defaults do
  @moduledoc """
  Default implementations for common provider behavior patterns.

  This module extracts shared logic between OpenAI-compatible providers (OpenAI, Groq, etc.)
  into reusable runtime functions and a `__using__` macro that provides default callback
  implementations.

  ## Usage

      defmodule MyProvider do
        @behaviour ReqLLM.Provider
        use ReqLLM.Provider.DSL, [...]
        use ReqLLM.Provider.Defaults

        # All default implementations are available and overridable
        # Override only what you need to customize
      end

  ## Design Principles

  - Runtime functions are pure and testable
  - Provider module is passed as first argument to access attributes
  - All defaults are `defoverridable` for selective customization
  - Providers can override individual methods or use helper functions directly

  ## Default Implementations

  The following methods get default implementations:

  - `prepare_request/4` - Standard chat/object/embedding request preparation
  - `attach/3` - OAuth Bearer authentication and standard pipeline steps
  - `build_body/1` - OpenAI-compatible request body construction
  - `encode_body/1` - OpenAI-compatible request body encoding
  - `decode_response/1` - Standard response decoding with error handling
  - `extract_usage/2` - Usage extraction from standard `usage` field
  - `translate_options/3` - No-op translation (pass-through)
  - `decode_stream_event/2` - OpenAI-compatible SSE event decoding
  - `attach_stream/4` - OpenAI-compatible streaming request building
  - `display_name/0` - Human-readable provider name from provider_id

  ## Runtime Functions

  All default implementations delegate to pure runtime functions that can be
  called independently:

  - `prepare_chat_request/4`
  - `prepare_object_request/4`
  - `prepare_json_schema_object_request/5`
  - `prepare_embedding_request/4`
  - `default_attach/3`
  - `default_build_body/1`
  - `default_encode_body/1`
  - `default_decode_response/1`
  - `default_extract_usage/2`
  - `default_translate_options/3`
  - `default_decode_stream_event/2`
  - `default_attach_stream/5`
  - `default_display_name/1`

  ## Customization Examples

      # Override just the body encoding while keeping everything else
      def build_body(request) do
        request
        |> ReqLLM.Provider.Defaults.default_build_body()
        |> Map.put(:my_provider_field, request.options[:my_provider_field])
      end

      def encode_body(request) do
        request
        |> ReqLLM.Provider.Defaults.encode_body_from_map(build_body(request))
        |> add_custom_headers()
      end

      # Use runtime functions directly for testing
      test "encoding produces correct format" do
        request = build_test_request()
        body = ReqLLM.Provider.Defaults.default_build_body(request)
        assert body[:model]
      end
  """

  alias ReqLLM.Provider.Defaults.Attach
  alias ReqLLM.Provider.Defaults.OpenAIDecoder
  alias ReqLLM.Provider.Defaults.OpenAIEncoder
  alias ReqLLM.Provider.Defaults.RequestPreparation
  alias ReqLLM.Provider.Defaults.ResponseDecoder
  alias ReqLLM.Provider.Defaults.StreamRequest

  @doc """
  Provides default implementations for common provider patterns.

  All methods are `defoverridable`, so providers can selectively override
  only the methods they need to customize.
  """
  defmacro __using__(_opts) do
    quote do
      @doc """
      Default implementation of prepare_request/4.

      Handles :chat, :object, and :embedding operations using OpenAI-compatible patterns.
      """
      @impl ReqLLM.Provider
      def prepare_request(operation, model_spec, input, opts) do
        ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
      end

      @doc """
      Default implementation of attach/3.

      Sets up Bearer token authentication and standard pipeline steps.
      """
      @impl ReqLLM.Provider
      def attach(request, model_input, user_opts) do
        ReqLLM.Provider.Defaults.default_attach(__MODULE__, request, model_input, user_opts)
      end

      @doc """
      Default implementation of encode_body/1.

      Encodes request body using OpenAI-compatible format for chat and embedding operations.
      """
      @impl ReqLLM.Provider
      def encode_body(request) do
        body = build_body(request)
        ReqLLM.Provider.Defaults.encode_body_from_map(request, body)
      end

      @doc """
      Default implementation of build_body/1.

      Builds request body using OpenAI-compatible format for chat and embedding operations.
      """
      @impl ReqLLM.Provider
      def build_body(request) do
        ReqLLM.Provider.Defaults.default_build_body(request)
      end

      @doc """
      Default implementation of decode_response/1.

      Handles success/error responses with standard ReqLLM.Response creation.
      """
      @impl ReqLLM.Provider
      def decode_response(request_response) do
        ReqLLM.Provider.Defaults.default_decode_response(request_response)
      end

      @doc """
      Default implementation of extract_usage/2.

      Extracts usage data from standard `usage` field in response body.
      """
      @impl ReqLLM.Provider
      def extract_usage(body, model) do
        ReqLLM.Provider.Defaults.default_extract_usage(body, model)
      end

      @doc """
      Default implementation of translate_options/3.

      Pass-through implementation that returns options unchanged.
      """
      @impl ReqLLM.Provider
      def translate_options(operation, model, opts) do
        ReqLLM.Provider.Defaults.default_translate_options(operation, model, opts)
      end

      @doc """
      Default implementation of decode_stream_event/2.

      Decodes SSE events using OpenAI-compatible format.
      """
      @impl ReqLLM.Provider
      def decode_stream_event(event, model) do
        ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)
      end

      @doc """
      Default implementation of attach_stream/4.

      Builds complete streaming requests using OpenAI-compatible format.
      """
      @impl ReqLLM.Provider
      def attach_stream(model, context, opts, finch_name) do
        processed_opts =
          ReqLLM.Provider.Options.process_stream!(
            __MODULE__,
            opts[:operation] || :chat,
            model,
            context,
            opts
          )

        ReqLLM.Provider.Defaults.default_attach_stream(
          __MODULE__,
          model,
          context,
          processed_opts,
          finch_name
        )
      end

      # Make all default implementations overridable
      defoverridable prepare_request: 4,
                     attach: 3,
                     build_body: 1,
                     encode_body: 1,
                     decode_response: 1,
                     extract_usage: 2,
                     translate_options: 3,
                     decode_stream_event: 2,
                     attach_stream: 4
    end
  end

  # Runtime implementation functions (pure and testable)

  @doc """
  Runtime implementation of prepare_request/4.

  Delegates to operation-specific preparation functions.
  """
  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_request(provider_mod, operation, model_spec, input, opts) do
    RequestPreparation.prepare_request(provider_mod, operation, model_spec, input, opts)
  end

  @doc """
  Prepares a chat completion request.
  """
  @spec prepare_chat_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_chat_request(provider_mod, model_spec, prompt, opts) do
    RequestPreparation.prepare_chat_request(provider_mod, model_spec, prompt, opts)
  end

  @doc """
  Prepares an object generation request using tool calling.
  """
  @spec prepare_object_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_object_request(provider_mod, model_spec, prompt, opts) do
    RequestPreparation.prepare_object_request(provider_mod, model_spec, prompt, opts)
  end

  @doc """
  Prepares an object generation request using a native `json_schema` response format.

  OpenAI-compatible local servers such as Ollama and LM Studio constrain output through
  `response_format` instead of a synthetic tool. The compiled schema is placed in
  `provider_options[:response_format]` regardless of the container shape the caller
  used, a token limit default is applied, and the request is prepared as a chat request
  with `operation: :object`. Pass `strict: true` to request strict schema adherence.
  """
  @spec prepare_json_schema_object_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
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
  Prepares an embedding generation request.
  """
  @spec prepare_embedding_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_embedding_request(provider_mod, model_spec, text, opts) do
    RequestPreparation.prepare_embedding_request(provider_mod, model_spec, text, opts)
  end

  @doc """
  Prepares a transcription (speech-to-text) request.

  Sends audio data as multipart/form-data to the provider's transcription endpoint.
  The audio is sent as a file part along with the model name and any provider options.
  """
  @spec prepare_transcription_request(module(), term(), binary(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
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
  Prepares a text-to-speech request.

  Sends a JSON POST to the provider's speech endpoint. The response is raw audio
  binary, so this bypasses the standard decode_response pipeline.
  """
  @spec prepare_speech_request(module(), term(), String.t(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_speech_request(provider_mod, model_spec, text, opts) do
    RequestPreparation.prepare_speech_request(provider_mod, model_spec, text, opts)
  end

  @doc """
  Filters out internal ReqLLM keys that should not be passed to Req.

  These keys are used by ReqLLM for internal processing but are not valid Req options.
  """
  @spec filter_req_opts(keyword()) :: keyword()
  def filter_req_opts(opts), do: Attach.filter_req_opts(opts)

  @spec default_attach(module(), Req.Request.t(), term(), keyword()) :: Req.Request.t()
  def default_attach(provider_mod, %Req.Request{} = request, model_input, user_opts) do
    Attach.default_attach(provider_mod, request, model_input, user_opts)
  end

  @doc false
  @spec attach_with_api_key(module(), Req.Request.t(), LLMDB.Model.t(), keyword(), binary(), [
          atom()
        ]) ::
          Req.Request.t()
  def attach_with_api_key(provider_mod, request, model, user_opts, api_key, extra_option_keys) do
    Attach.attach_with_api_key(
      provider_mod,
      request,
      model,
      user_opts,
      api_key,
      extra_option_keys
    )
  end

  @spec merge_finch_options(keyword(), keyword()) :: keyword()
  def merge_finch_options(request_options, defaults \\ []) do
    Attach.merge_finch_options(request_options, defaults)
  end

  @spec finch_option(Req.Request.t(), keyword()) :: keyword()
  def finch_option(%Req.Request{} = request, options \\ []) do
    Attach.finch_option(request, options)
  end

  @doc """
  Fetches API key and extra common option keys.
  """
  @spec fetch_api_key_and_extra_options(module(), LLMDB.Model.t(), keyword()) ::
          {binary(), [atom()]}
  def fetch_api_key_and_extra_options(provider_mod, model, user_opts) do
    Attach.fetch_api_key_and_extra_options(provider_mod, model, user_opts)
  end

  @doc """
  Returns extra option keys that should be registered on Req requests.
  """
  @spec extra_option_keys(module()) :: [atom()]
  def extra_option_keys(provider_mod), do: Attach.extra_option_keys(provider_mod)

  @doc """
  Default body encoding for OpenAI-compatible APIs.
  """
  @spec default_encode_body(Req.Request.t()) :: Req.Request.t()
  def default_encode_body(request), do: OpenAIEncoder.default_encode_body(request)

  @doc """
  Default body building for OpenAI-compatible APIs.
  """
  @spec default_build_body(Req.Request.t()) :: map()
  def default_build_body(request), do: OpenAIEncoder.default_build_body(request)

  @doc """
  Encode a request body map as JSON and attach it to the Req request.
  """
  @spec encode_body_from_map(Req.Request.t(), map()) :: Req.Request.t()
  def encode_body_from_map(request, body), do: OpenAIEncoder.encode_body_from_map(request, body)

  @doc """
  Default response decoding with success/error handling.
  """
  @spec default_decode_response({Req.Request.t(), Req.Response.t()}) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def default_decode_response({req, resp}) do
    ResponseDecoder.default_decode_response({req, resp})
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

  def default_extract_usage(_, _), do: {:error, :invalid_body}

  @doc """
  Default options translation (pass-through).
  """
  @spec default_translate_options(atom(), LLMDB.Model.t(), keyword()) ::
          {keyword(), [String.t()]}
  def default_translate_options(_operation, _model, opts) do
    {opts, []}
  end

  @doc """
  Default implementation of attach_stream/4.

  Builds complete streaming requests using OpenAI-compatible format and returns
  a complete Finch.Request.t() ready for streaming execution.
  """
  @spec default_attach_stream(
          module(),
          LLMDB.Model.t(),
          ReqLLM.Context.t(),
          keyword(),
          atom()
        ) :: {:ok, Finch.Request.t()} | {:error, Exception.t()}
  def default_attach_stream(provider_mod, model, context, opts, finch_name) do
    StreamRequest.default_attach_stream(provider_mod, model, context, opts, finch_name)
  end

  @doc """
  Default display name implementation.

  Returns a human-readable display name based on the provider_id from DSL,
  or falls back to capitalizing the module name.
  """
  @spec default_display_name(module()) :: String.t()
  def default_display_name(provider_mod) do
    # Try to get provider_id from DSL metadata first
    case function_exported?(provider_mod, :provider_id, 0) do
      true ->
        provider_mod.provider_id()
        |> Atom.to_string()
        |> String.capitalize()

      false ->
        # Fallback to module name
        provider_mod
        |> Module.split()
        |> List.last()
        |> String.replace("Provider", "")
    end
  end

  @doc """
  Encodes ReqLLM.Context to OpenAI-compatible format.

  This function moves the logic from ReqLLM.Context.Codec.Map directly into
  Provider.Defaults for the protocol removal refactoring.

  Message `metadata` is ReqLLM's internal record (for example the raw tool
  output under `ReqLLM.ToolResult.metadata_key/0`) and is not part of the Chat
  Completions message shape, so it is left out by default. Pass
  `include_metadata?: true` only when the encoded messages stay in process and
  are converted further, never when they are sent as-is.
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

  Returns `:ok` if all file attachments are images (JPEG, PNG, GIF, WebP),
  or `{:error, reason}` with a descriptive message if non-image files are found.

  This is used by providers like OpenAI and xAI that only support image attachments
  via their Chat Completions API.
  """
  @spec validate_image_only_attachments(ReqLLM.Context.t()) :: :ok | {:error, String.t()}
  def validate_image_only_attachments(context) do
    OpenAIEncoder.validate_image_only_attachments(context)
  end

  @doc """
  Decodes OpenAI-format response body to ReqLLM.Response.

  This function moves the logic from ReqLLM.Response.Codec.Map directly into
  Provider.Defaults for the protocol removal refactoring.
  """
  @spec decode_response_body_openai_format(map(), LLMDB.Model.t()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def decode_response_body_openai_format(data, model) when is_map(data) do
    OpenAIDecoder.decode_response_body_openai_format(data, model)
  end

  @doc """
  Default SSE event decoding for OpenAI-compatible providers.

  This function moves the logic from ReqLLM.Response.Codec.Map directly into
  Provider.Defaults for the protocol removal refactoring.
  """
  @spec default_decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def default_decode_stream_event(event, model) do
    OpenAIDecoder.default_decode_stream_event(event, model)
  end

  @doc """
  Normalize OpenAI annotation maps to the flat Responses API shape.

  Chat Completions nests url_citation fields under `"url_citation"`, while the
  Responses API returns them flat. Both normalize to the flat form so
  `ReqLLM.Response.annotations/1` yields a single shape across API surfaces:

      %{"type" => "url_citation", "url" => ..., "title" => ..., "start_index" => ..., "end_index" => ...}

  Other annotation types (`file_citation`, `file_path`, ...) are already flat
  and pass through unchanged. Non-list input returns `[]`.
  """
  @spec normalize_openai_annotations(term()) :: [map()]
  def normalize_openai_annotations(annotations) do
    OpenAIDecoder.normalize_openai_annotations(annotations)
  end

  @doc """
  Build a complete OpenAI-style chat body from a Req request.

  This helper function encodes context, adds common options (temperature, max_tokens, etc.),
  converts tools to OpenAI schema, and handles stream flags. Providers can use this as a
  starting point and add provider-specific fields.

  ## Example

      def encode_body(req) do
        body = Defaults.build_openai_chat_body(req)
        |> Map.put(:my_provider_field, req.options[:my_provider_field])

        req
        |> Req.Request.put_header("content-type", "application/json")
        |> Map.put(:body, Jason.encode!(body))
      end
  """
  def build_openai_chat_body(request), do: OpenAIEncoder.build_openai_chat_body(request)
end
