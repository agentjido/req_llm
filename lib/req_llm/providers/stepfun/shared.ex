defmodule ReqLLM.Providers.StepFun.Shared do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Streaming.SSE

  @speech_models ~w(stepaudio-3-tts stepaudio-2.5-tts)
  @transcription_models ~w(stepaudio-3-asr-max stepaudio-2.5-asr)

  @spec provider_schema() :: keyword()
  def provider_schema do
    [
      reasoning_format: [
        type: {:in, ~w(general deepseek-style)},
        doc: "Reasoning response field"
      ],
      instruction: [type: :string, doc: "Speech delivery instructions"],
      volume: [type: :float, doc: "Speech volume multiplier"],
      sample_rate: [type: :pos_integer, doc: "Speech output sample rate"],
      pronunciation_map: [type: :map, doc: "Speech pronunciation rules"],
      markdown_filter: [type: :boolean, doc: "Filter Markdown from speech input"],
      stream_format: [type: {:in, ~w(audio sse)}, doc: "Speech response format"],
      return_url: [type: :boolean, doc: "Return an audio URL instead of audio bytes"],
      enable_itn: [type: :boolean, doc: "Normalize numbers and dates in transcripts"],
      audio_format: [
        type: :map,
        doc: "ASR input format, including PCM rate, bits, and channel"
      ]
    ]
  end

  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(provider, :speech, model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- require_model(model, @speech_models, :speech),
         :ok <- require_binary_speech(opts) do
      provider_options =
        opts
        |> Keyword.get(:provider_options, [])
        |> Map.new()
        |> maybe_put(:language, opts[:language])

      opts =
        opts
        |> Keyword.put_new(:voice, "soft-spoken-gentleman")
        |> Keyword.put(:provider_options, provider_options)
        |> Keyword.put(:base_url, Options.effective_base_url(provider, model, opts))

      Defaults.prepare_speech_request(provider, model, text, opts)
    end
  end

  def prepare_request(provider, :transcription, model_spec, audio, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- require_model(model, @transcription_models, :transcription),
         {:ok, format} <- input_format(opts) do
      provider_options = Map.new(Keyword.get(opts, :provider_options, []))

      transcription =
        %{model: model.provider_model_id || model.id}
        |> maybe_put(:language, opts[:language])
        |> maybe_put(:enable_itn, option(provider_options, :enable_itn))

      body = %{
        audio: %{
          data: Base.encode64(audio),
          input: %{transcription: transcription, format: format}
        }
      }

      timeout = Keyword.get(opts, :receive_timeout, 120_000)
      key = ReqLLM.Keys.get!(model, opts)

      headers = [
        {"content-type", "application/json"},
        {"accept", "text/event-stream"},
        {"authorization", "Bearer " <> key}
      ]

      private =
        HTTPRequest.base_private(provider, model, :transcription, opts, %{
          audio_bytes: byte_size(audio),
          media_type: Keyword.get(opts, :media_type, "audio/mpeg")
        })

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: Options.effective_base_url(provider, model, opts),
         url: "/audio/asr/sse",
         headers: headers,
         opts: opts,
         default_timeout: timeout,
         default_pool_timeout: true,
         request_options: %{json: body, decode_body: false},
         private: private
       )}
    end
  end

  def prepare_request(provider, operation, model_spec, input, opts)
      when operation in [:chat, :object] do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- require_chat_model(model) do
      Defaults.prepare_request(provider, operation, model, input, opts)
    end
  end

  def prepare_request(_provider, operation, _model, _input, _opts) do
    invalid("StepFun does not support #{operation} through this provider")
  end

  @spec build_body(atom(), LLMDB.Model.t(), term(), keyword()) :: map()
  def build_body(operation, model, input, opts) do
    context =
      case input do
        %Context{} = ctx -> ctx
        _other -> opts[:context]
      end

    wire_context = encode_media_context(context)
    opts_with_wire = Keyword.put(opts, :context, wire_context)
    provider_opts = opts[:provider_options] || []

    reasoning_format =
      opts[:reasoning_format] || provider_opts[:reasoning_format] || "deepseek-style"

    Defaults.default_build_body(operation, model, wire_context, opts_with_wire)
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
    |> restore_media_content(context)
    |> Map.put(:reasoning_format, reasoning_format)
    |> maybe_put(:reasoning_effort, reasoning_effort(opts[:reasoning_effort]))
  end

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_response(%Request{} = request, %HTTPResponse{} = response) do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    case operation do
      :transcription -> decode_transcription_response(request, response)
      :speech -> decode_speech_response(request, response)
      _other -> Defaults.default_decode_response(request, response)
    end
  end

  @spec decode_transcription_response(Request.t(), HTTPResponse.t()) ::
          {:ok, map()} | {:error, Exception.t()}
  def decode_transcription_response(
        %Request{},
        %HTTPResponse{status: status, body: body}
      )
      when status in 200..299 and is_binary(body) do
    decode_transcript(body)
  end

  def decode_transcription_response(
        %Request{},
        %HTTPResponse{status: status, body: body}
      )
      when status in 200..299 and is_map(body) do
    {:ok, body}
  end

  def decode_transcription_response(%Request{} = request, %HTTPResponse{} = response) do
    {:error, HTTPErrorMapping.from_http_response(request, response)}
  end

  defp decode_speech_response(%Request{}, %HTTPResponse{status: status, body: body})
       when status in 200..299 do
    {:ok, body}
  end

  defp decode_speech_response(%Request{} = request, %HTTPResponse{} = response) do
    {:error, HTTPErrorMapping.from_http_response(request, response)}
  end

  defp decode_transcript(body) do
    body
    |> SSE.parse_sse_binary()
    |> Enum.reduce_while({:ok, nil}, fn event, {:ok, transcript} ->
      case event.data do
        %{"type" => "transcript.text.done", "text" => text} = data when is_binary(text) ->
          {:cont, {:ok, Map.take(data, ["text", "usage", "language", "duration"])}}

        %{"type" => "transcript.text.delta"} ->
          {:cont, {:ok, transcript}}

        %{"type" => type} = data when type in ["error", "transcript.text.error"] ->
          {:halt,
           {:error,
            ReqLLM.Error.API.Response.exception(
              reason: "StepFun transcription failed",
              status: 200,
              response_body: data
            )}}

        "[DONE]" ->
          {:cont, {:ok, transcript}}

        _other ->
          {:halt, invalid_response("StepFun returned an invalid transcription event")}
      end
    end)
    |> case do
      {:ok, nil} -> invalid_response("StepFun transcription ended without a final transcript")
      result -> result
    end
  end

  defp input_format(opts) do
    provider_options = Map.new(Keyword.get(opts, :provider_options, []))

    format =
      option(provider_options, :audio_format) ||
        %{type: media_format(Keyword.get(opts, :media_type, "audio/mpeg"))}

    type = option(format, :type)

    cond do
      type not in ~w(ogg mp3 wav pcm m4a) ->
        invalid("StepFun ASR requires ogg, mp3, wav, pcm, or m4a audio")

      type == "pcm" and
          not Enum.all?(
            [:rate, :bits, :channel],
            &(is_integer(option(format, &1)) and option(format, &1) > 0)
          ) ->
        invalid("StepFun PCM input requires audio_format rate, bits, and channel")

      true ->
        {:ok, format}
    end
  end

  defp media_format("audio/mpeg"), do: "mp3"
  defp media_format("audio/mp3"), do: "mp3"
  defp media_format("audio/wav"), do: "wav"
  defp media_format("audio/x-wav"), do: "wav"
  defp media_format("audio/ogg"), do: "ogg"
  defp media_format("audio/opus"), do: "ogg"
  defp media_format("audio/mp4"), do: "m4a"
  defp media_format("audio/m4a"), do: "m4a"
  defp media_format("audio/pcm"), do: "pcm"
  defp media_format(_other), do: nil

  defp require_binary_speech(opts) do
    provider_options = Map.new(Keyword.get(opts, :provider_options, []))

    cond do
      option(provider_options, :return_url) == true ->
        invalid("ReqLLM.speak requires audio bytes; StepFun return_url is not supported")

      option(provider_options, :stream_format) == "sse" ->
        invalid("ReqLLM.speak requires audio bytes; StepFun SSE speech is not supported")

      Keyword.get(opts, :output_format, :mp3) not in [:wav, :mp3, :flac, :opus, :pcm] ->
        invalid("StepFun speech requires wav, mp3, flac, opus, or pcm output")

      true ->
        :ok
    end
  end

  defp require_model(model, supported, operation) do
    if (model.provider_model_id || model.id) in supported do
      :ok
    else
      invalid("StepFun #{operation} supports #{Enum.join(supported, ", ")}")
    end
  end

  defp require_chat_model(model) do
    id = model.provider_model_id || model.id

    if get_in(model.capabilities || %{}, [:chat]) == false or
         String.contains?(id, ["-tts", "-asr", "-realtime", "-gen-", "-music-"]) do
      invalid("StepFun model #{id} does not use the Chat Completions API")
    else
      :ok
    end
  end

  defp encode_media_context(%Context{} = context) do
    messages = Context.to_list(context)
    %{context | messages: Enum.map(messages, &encode_media_message/1)}
  end

  defp encode_media_context(context), do: context

  defp encode_media_message(%Message{content: content} = message) when is_list(content) do
    content =
      Enum.map(content, fn part ->
        if media_part?(part), do: ContentPart.text(""), else: part
      end)

    %{message | content: content}
  end

  defp encode_media_message(message), do: message

  defp restore_media_content(%{messages: messages} = body, %Context{} = context) do
    %{
      body
      | messages: Enum.zip_with(messages, Context.to_list(context), &restore_media_message/2)
    }
  end

  defp restore_media_content(body, _context), do: body

  defp restore_media_message(encoded, %Message{content: content}) when is_list(content) do
    if Enum.any?(content, &media_part?/1) do
      Map.put(encoded, :content, Enum.flat_map(content, &encode_content_part/1))
    else
      encoded
    end
  end

  defp restore_media_message(encoded, _original), do: encoded

  defp media_part?(%ContentPart{type: :video_url}), do: true

  defp media_part?(%ContentPart{type: :file, media_type: "audio/" <> _}), do: true

  defp media_part?(_other), do: false

  defp encode_content_part(%ContentPart{type: :file, data: data, media_type: media_type})
       when is_binary(data) and
              media_type in ["audio/mpeg", "audio/mp3", "audio/wav", "audio/x-wav"] do
    media_type =
      if media_type in ["audio/wav", "audio/x-wav"], do: "audio/wav", else: "audio/mpeg"

    [
      %{
        type: "input_audio",
        input_audio: %{data: "data:#{media_type};base64,#{Base.encode64(data)}"}
      }
    ]
  end

  defp encode_content_part(%ContentPart{type: :file, media_type: "audio/" <> _}) do
    raise ReqLLM.Error.Invalid.Message.exception(
            reason: "StepFun chat requires MP3 or WAV audio bytes"
          )
  end

  defp encode_content_part(%ContentPart{type: :video_url, url: url}) do
    [%{type: "video_url", video_url: %{url: url}}]
  end

  defp encode_content_part(%ContentPart{type: :thinking}), do: []

  defp encode_content_part(part) do
    context = Context.new([%Message{role: :user, content: [part]}])
    %{messages: [%{content: content}]} = Defaults.encode_context_to_openai_format(context, "")

    case content do
      text when is_binary(text) -> [%{type: "text", text: text}]
      blocks when is_list(blocks) -> blocks
    end
  end

  defp reasoning_effort(nil), do: nil
  defp reasoning_effort(:default), do: nil
  defp reasoning_effort(effort), do: to_string(effort)

  defp option(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp invalid(message) do
    {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}
  end

  defp invalid_response(message) do
    {:error, ReqLLM.Error.API.Response.exception(reason: message, status: 200)}
  end
end
