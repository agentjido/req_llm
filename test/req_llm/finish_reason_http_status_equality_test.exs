defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldDefaultsResponseBuilder do
  @moduledoc false

  def normalize_finish_reason(nil), do: nil
  def normalize_finish_reason(reason) when is_atom(reason), do: reason
  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("completed"), do: :stop
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("max_tokens"), do: :length
  def normalize_finish_reason("max_output_tokens"), do: :length
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason("tool_use"), do: :tool_calls
  def normalize_finish_reason("end_turn"), do: :stop
  def normalize_finish_reason("error"), do: :error
  def normalize_finish_reason("cancelled"), do: :cancelled
  def normalize_finish_reason("incomplete"), do: :incomplete
  def normalize_finish_reason(_other), do: :unknown
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldResponseStream do
  @moduledoc false

  def normalize_finish_reason(nil), do: nil
  def normalize_finish_reason(reason) when is_atom(reason), do: reason
  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("completed"), do: :stop
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("max_tokens"), do: :length
  def normalize_finish_reason("max_output_tokens"), do: :length
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason("tool_use"), do: :tool_calls
  def normalize_finish_reason("end_turn"), do: :stop
  def normalize_finish_reason("error"), do: :error
  def normalize_finish_reason("cancelled"), do: :cancelled
  def normalize_finish_reason("incomplete"), do: :incomplete
  def normalize_finish_reason(_other), do: :unknown
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldResponseClassify do
  @moduledoc false

  def classify_finish_reason(raw_finish_reason) do
    raw_finish_reason
    |> reason_to_string_for_classify()
    |> normalize_finish_reason_for_classify()
  end

  defp reason_to_string_for_classify(nil), do: nil
  defp reason_to_string_for_classify(reason) when is_binary(reason), do: reason
  defp reason_to_string_for_classify(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_to_string_for_classify(_), do: "__unknown__"

  defp normalize_finish_reason_for_classify(nil), do: nil
  defp normalize_finish_reason_for_classify("stop"), do: :stop
  defp normalize_finish_reason_for_classify("completed"), do: :stop
  defp normalize_finish_reason_for_classify("tool_calls"), do: :tool_calls
  defp normalize_finish_reason_for_classify("tool_use"), do: :tool_calls
  defp normalize_finish_reason_for_classify("length"), do: :length
  defp normalize_finish_reason_for_classify("max_tokens"), do: :length
  defp normalize_finish_reason_for_classify("max_output_tokens"), do: :length
  defp normalize_finish_reason_for_classify("content_filter"), do: :content_filter
  defp normalize_finish_reason_for_classify("end_turn"), do: :stop
  defp normalize_finish_reason_for_classify("error"), do: :error
  defp normalize_finish_reason_for_classify("cancelled"), do: :cancelled
  defp normalize_finish_reason_for_classify("incomplete"), do: :incomplete
  defp normalize_finish_reason_for_classify("unknown"), do: :unknown
  defp normalize_finish_reason_for_classify(_), do: :unknown
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldStreamResponse do
  @moduledoc false

  def finish_reason(metadata) do
    case metadata do
      %{finish_reason: finish_reason} when is_atom(finish_reason) ->
        normalize_finish_reason(finish_reason)

      %{finish_reason: finish_reason} when is_binary(finish_reason) ->
        normalize_finish_reason(finish_reason)

      _ ->
        nil
    end
  end

  defp normalize_finish_reason(reason) when is_atom(reason) do
    case reason do
      :tool_use -> :tool_calls
      :completed -> :stop
      :end_turn -> :stop
      :max_tokens -> :length
      :max_output_tokens -> :length
      :stop -> :stop
      :tool_calls -> :tool_calls
      :length -> :length
      :content_filter -> :content_filter
      :error -> :error
      :cancelled -> :cancelled
      :incomplete -> :incomplete
      :unknown -> :unknown
      _ -> :unknown
    end
  end

  defp normalize_finish_reason(reason) when is_binary(reason) do
    case reason do
      "stop" -> :stop
      "completed" -> :stop
      "tool_calls" -> :tool_calls
      "tool_use" -> :tool_calls
      "length" -> :length
      "max_tokens" -> :length
      "max_output_tokens" -> :length
      "content_filter" -> :content_filter
      "end_turn" -> :stop
      "error" -> :error
      "cancelled" -> :cancelled
      "incomplete" -> :incomplete
      "unknown" -> :unknown
      _ -> :unknown
    end
  end
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldEventProjector do
  @moduledoc false

  def normalize_finish_reason(nil), do: :unknown

  def normalize_finish_reason(reason) when is_atom(reason),
    do: normalize_finish_reason_atom(reason)

  def normalize_finish_reason(reason) when is_binary(reason) do
    case reason do
      "stop" -> :stop
      "completed" -> :stop
      "end_turn" -> :stop
      "tool_calls" -> :tool_calls
      "tool_use" -> :tool_calls
      "length" -> :length
      "max_tokens" -> :length
      "max_output_tokens" -> :length
      "content_filter" -> :content_filter
      "error" -> :error
      "cancelled" -> :cancelled
      "incomplete" -> :incomplete
      _other -> :unknown
    end
  end

  def normalize_finish_reason(_reason), do: :unknown

  defp normalize_finish_reason_atom(:tool_use), do: :tool_calls
  defp normalize_finish_reason_atom(:completed), do: :stop
  defp normalize_finish_reason_atom(:end_turn), do: :stop
  defp normalize_finish_reason_atom(:max_tokens), do: :length
  defp normalize_finish_reason_atom(:max_output_tokens), do: :length

  defp normalize_finish_reason_atom(reason)
       when reason in [
              :stop,
              :tool_calls,
              :length,
              :content_filter,
              :error,
              :cancelled,
              :incomplete,
              :unknown
            ],
       do: reason

  defp normalize_finish_reason_atom(_reason), do: :unknown
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldOpenAIDecoder do
  @moduledoc false

  def parse_openai_finish_reason("stop"), do: :stop
  def parse_openai_finish_reason("length"), do: :length
  def parse_openai_finish_reason("tool_calls"), do: :tool_calls
  def parse_openai_finish_reason("content_filter"), do: :content_filter
  def parse_openai_finish_reason("max_tokens"), do: :length
  def parse_openai_finish_reason("max_output_tokens"), do: :length
  def parse_openai_finish_reason(reason) when is_binary(reason), do: :error
  def parse_openai_finish_reason(_), do: nil
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldBedrockOpenAI do
  @moduledoc false

  def parse_finish_reason("stop"), do: :stop
  def parse_finish_reason("length"), do: :length
  def parse_finish_reason("tool_calls"), do: :tool_calls
  def parse_finish_reason(_), do: :stop
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldResponsesUsage do
  @moduledoc false

  def determine_finish_reason(body, tool_calls, refusals) do
    case body["status"] do
      "completed" ->
        cond do
          refusals != [] -> :content_filter
          tool_calls != [] -> :tool_calls
          true -> :stop
        end

      "incomplete" ->
        reason = get_in(body, ["incomplete_details", "reason"]) || "length"
        normalize_finish_reason(reason)

      _ ->
        :stop
    end
  end

  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("max_tokens"), do: :length
  def normalize_finish_reason("max_output_tokens"), do: :length
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason(_), do: :error
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldAnthropicResponse do
  @moduledoc false

  def buffered_finish_reason(stop_reason), do: parse_finish_reason(stop_reason)

  def message_delta_finish_reason(stop_reason), do: parse_finish_reason(stop_reason) || :unknown

  defp parse_finish_reason("stop"), do: :stop
  defp parse_finish_reason("end_turn"), do: :stop
  defp parse_finish_reason("stop_sequence"), do: :stop
  defp parse_finish_reason("max_tokens"), do: :length
  defp parse_finish_reason("model_context_window_exceeded"), do: :length
  defp parse_finish_reason("tool_use"), do: :tool_calls
  defp parse_finish_reason("pause_turn"), do: :incomplete
  defp parse_finish_reason("refusal"), do: :content_filter
  defp parse_finish_reason("content_filter"), do: :content_filter
  defp parse_finish_reason(reason) when is_binary(reason), do: :unknown
  defp parse_finish_reason(_), do: nil
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldBedrockConverse do
  @moduledoc false

  def map_stop_reason("end_turn"), do: :stop
  def map_stop_reason("tool_use"), do: :tool_calls
  def map_stop_reason("max_tokens"), do: :length
  def map_stop_reason("model_context_window_exceeded"), do: :length
  def map_stop_reason("stop_sequence"), do: :stop
  def map_stop_reason("content_filtered"), do: :content_filter
  def map_stop_reason("guardrail_intervened"), do: :content_filter
  def map_stop_reason("malformed_model_output"), do: :error
  def map_stop_reason("malformed_tool_use"), do: :error
  def map_stop_reason(_), do: :unknown
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldGoogleResponseDecoder do
  @moduledoc false

  def normalize_google_finish_reason("STOP"), do: "stop"
  def normalize_google_finish_reason("MAX_TOKENS"), do: "length"
  def normalize_google_finish_reason("SAFETY"), do: "content_filter"
  def normalize_google_finish_reason("RECITATION"), do: "content_filter"
  def normalize_google_finish_reason("BLOCKLIST"), do: "content_filter"
  def normalize_google_finish_reason("PROHIBITED_CONTENT"), do: "content_filter"
  def normalize_google_finish_reason("SPII"), do: "content_filter"
  def normalize_google_finish_reason("LANGUAGE"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_SAFETY"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_PROHIBITED_CONTENT"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_RECITATION"), do: "content_filter"
  def normalize_google_finish_reason("OTHER"), do: "error"
  def normalize_google_finish_reason(_), do: "error"
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldLlama do
  @moduledoc false

  def parse_stop_reason("stop"), do: :stop
  def parse_stop_reason("length"), do: :length
  def parse_stop_reason(_reason), do: :stop
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest.OldOperationErrors do
  @moduledoc false

  def rerank(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Rerank request failed",
       status: status,
       response_body: body
     )}
  end

  def transcription(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Transcription request failed",
       status: status,
       response_body: body
     )}
  end

  def generation(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Request failed",
       status: status,
       response_body: body
     )}
  end

  def embedding(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Request failed",
       status: status,
       response_body: body
     )}
  end

  def video(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Request failed",
       status: status,
       response_body: body
     )}
  end

  def speech(%Req.Response{status: status, body: body}) do
    error_body = parse_error_body(body)

    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Speech generation failed",
       status: status,
       response_body: error_body
     )}
  end

  def ocr(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: OCR request failed",
       status: status,
       response_body: body
     )}
  end

  def compaction(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: compaction request failed",
       status: status,
       response_body: body
     )}
  end

  def images(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Request failed",
       status: status,
       response_body: body
     )}
  end

  def parse_error_body(body) when is_map(body), do: body

  def parse_error_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  def parse_error_body(body), do: body
end

defmodule ReqLLM.FinishReasonHTTPStatusEqualityTest do
  use ExUnit.Case, async: true

  alias ReqLLM.FinishReasonHTTPStatusEqualityTest, as: Old
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Provider.FinishReason

  @vocabulary [
    "stop",
    "completed",
    "end_turn",
    "stop_sequence",
    "tool_calls",
    "tool_call",
    "tool_use",
    "length",
    "max_tokens",
    "max_output_tokens",
    "model_context_window_exceeded",
    "content_filter",
    "content_filtered",
    "guardrail_intervened",
    "refusal",
    "pause_turn",
    "malformed_model_output",
    "malformed_tool_use",
    "error",
    "cancelled",
    "incomplete",
    "unknown",
    "__unknown__",
    "function_call",
    "STOP",
    "MAX_TOKENS",
    "SAFETY",
    "RECITATION",
    "BLOCKLIST",
    "PROHIBITED_CONTENT",
    "SPII",
    "LANGUAGE",
    "IMAGE_SAFETY",
    "IMAGE_PROHIBITED_CONTENT",
    "IMAGE_RECITATION",
    "IMAGE_OTHER",
    "NO_IMAGE",
    "OTHER",
    "MALFORMED_FUNCTION_CALL",
    "UNEXPECTED_TOOL_CALL",
    "TOO_MANY_TOOL_CALLS",
    "FINISH_REASON_UNSPECIFIED",
    "Stop",
    "stop ",
    "",
    "something_new"
  ]

  @atoms [
    nil,
    true,
    false,
    :stop,
    :completed,
    :end_turn,
    :tool_calls,
    :tool_use,
    :length,
    :max_tokens,
    :max_output_tokens,
    :content_filter,
    :error,
    :cancelled,
    :incomplete,
    :unknown,
    :refusal,
    :pause_turn,
    :something_new
  ]

  @others [0, 1, 1.5, ~c"stop", %{}, %{"reason" => "stop"}, [], ["stop"], {:stop}, <<255>>]

  @statuses [400, 401, 403, 404, 408, 409, 413, 422, 429, 500, 502, 503, 504, 529]

  @fixture_keys ~w(finish_reason stop_reason finishReason stopReason)

  defp fixture_values do
    "test/support/fixtures/**/*.json"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      ~r/\\?"(?:#{Enum.join(@fixture_keys, "|")})\\?"\s*:\s*\\?"([A-Za-z_]+)/
      |> Regex.scan(File.read!(path), capture: :all_but_first)
      |> List.flatten()
    end)
    |> Enum.uniq()
  end

  defp inputs do
    Enum.uniq(@vocabulary ++ fixture_values() ++ Enum.map(@vocabulary, &String.upcase/1)) ++
      @atoms ++ @others
  end

  defp compare(label, inputs, old_fun, new_fun) do
    mismatches =
      Enum.flat_map(inputs, fn input ->
        old = old_fun.(input)
        new = new_fun.(input)
        if old === new, do: [], else: [{input, old, new}]
      end)

    assert mismatches == [], "#{label} differs: #{inspect(mismatches)}"
    length(inputs)
  end

  defp total(counts), do: Enum.sum(counts)

  describe "finish reasons" do
    test "fixture values are part of the compared vocabulary" do
      values = fixture_values()

      assert "stop" in values
      assert "end_turn" in values
      assert "STOP" in values
    end

    test "each moved copy equals the shared normalizer for every input" do
      inputs = inputs()

      counts = [
        compare(
          "defaults response builder",
          inputs,
          &Old.OldDefaultsResponseBuilder.normalize_finish_reason/1,
          &FinishReason.normalize(:chunk_metadata, &1)
        ),
        compare(
          "response stream",
          inputs,
          &Old.OldResponseStream.normalize_finish_reason/1,
          &FinishReason.normalize(:chunk_metadata, &1)
        ),
        compare(
          "openai chat decoder",
          inputs,
          &Old.OldOpenAIDecoder.parse_openai_finish_reason/1,
          &FinishReason.normalize(:openai_chat, &1)
        ),
        compare(
          "bedrock openai-format decoder",
          inputs,
          &Old.OldBedrockOpenAI.parse_finish_reason/1,
          &FinishReason.normalize(:openai_chat_stop_default, &1)
        ),
        compare(
          "responses usage",
          inputs,
          &Old.OldResponsesUsage.normalize_finish_reason/1,
          &FinishReason.normalize(:openai_responses, &1)
        ),
        compare(
          "anthropic buffered",
          inputs,
          &Old.OldAnthropicResponse.buffered_finish_reason/1,
          &FinishReason.normalize(:anthropic_messages, &1)
        ),
        compare(
          "anthropic message_delta",
          inputs,
          &Old.OldAnthropicResponse.message_delta_finish_reason/1,
          &(FinishReason.normalize(:anthropic_messages, &1) || :unknown)
        ),
        compare(
          "bedrock converse",
          inputs,
          &Old.OldBedrockConverse.map_stop_reason/1,
          &FinishReason.normalize(:bedrock_converse, &1)
        ),
        compare(
          "gemini",
          inputs,
          &Old.OldGoogleResponseDecoder.normalize_google_finish_reason/1,
          &FinishReason.normalize(:gemini, &1)
        ),
        compare(
          "llama",
          inputs,
          &Old.OldLlama.parse_stop_reason/1,
          &FinishReason.normalize(:llama, &1)
        ),
        compare(
          "llama public function",
          inputs,
          &Old.OldLlama.parse_stop_reason/1,
          &ReqLLM.Providers.Meta.Llama.parse_stop_reason/1
        ),
        compare(
          "event projector",
          inputs,
          &Old.OldEventProjector.normalize_finish_reason/1,
          &FinishReason.normalize(:canonical, &1)
        )
      ]

      assert total(counts) == 12 * length(inputs)
    end

    test "Response.classify/1 gives the old finish reason for every input" do
      inputs = inputs()

      compare(
        "response classify",
        inputs,
        &Old.OldResponseClassify.classify_finish_reason/1,
        fn reason ->
          ReqLLM.Response.classify(%ReqLLM.Response{
            id: "r",
            model: "m",
            context: ReqLLM.Context.new([]),
            finish_reason: reason
          }).finish_reason
        end
      )
    end

    test "StreamResponse.finish_reason/1 gives the old value for every input" do
      inputs = inputs()

      compare(
        "stream response",
        [:missing | inputs],
        fn
          :missing -> Old.OldStreamResponse.finish_reason(%{})
          reason -> Old.OldStreamResponse.finish_reason(%{finish_reason: reason})
        end,
        fn input ->
          metadata = if input == :missing, do: %{}, else: %{finish_reason: input}

          {:ok, handle} = ReqLLM.StreamResponse.MetadataHandle.start_link(fn -> metadata end)

          result =
            ReqLLM.StreamResponse.finish_reason(%ReqLLM.StreamResponse{
              stream: [],
              metadata_handle: handle,
              cancel: fn -> :ok end,
              model: nil,
              context: nil
            })

          ReqLLM.StreamResponse.MetadataHandle.stop(handle)
          result
        end
      )
    end

    test "Responses API determine_finish_reason/3 equals the old function" do
      reasons = [nil | inputs()]

      bodies =
        for status <- ["completed", "incomplete", "in_progress", "failed", nil],
            reason <- reasons do
          details = if reason == nil, do: %{}, else: %{"reason" => reason}
          %{"status" => status, "incomplete_details" => details}
        end

      lists = [[], [:item]]

      cases = for body <- bodies, tools <- lists, refusals <- lists, do: {body, tools, refusals}

      compare(
        "responses determine_finish_reason",
        cases,
        fn {body, tools, refusals} ->
          Old.OldResponsesUsage.determine_finish_reason(body, tools, refusals)
        end,
        fn {body, tools, refusals} ->
          ReqLLM.Providers.OpenAI.ResponsesAPI.Usage.determine_finish_reason(
            body,
            tools,
            refusals
          )
        end
      )
    end
  end

  describe "HTTP status errors of the operation modules" do
    @sites [
      rerank: "Rerank request failed",
      transcription: "Transcription request failed",
      generation: "Request failed",
      embedding: "Request failed",
      video: "Request failed",
      speech: "Speech generation failed",
      ocr: "OCR request failed",
      compaction: "compaction request failed",
      images: "Request failed"
    ]

    defp bodies do
      [
        nil,
        "",
        "plain failure text",
        "{not json",
        %{"error" => "string error"},
        %{"error" => %{"message" => "nested message", "type" => "invalid_request_error"}},
        %{"message" => "top level message"},
        [%{"error" => %{"message" => "listed"}}],
        ~s({"error":{"message":"json text"}})
      ]
    end

    defp comparable_error({:error, %{__exception__: true} = error}) do
      {:error,
       error
       |> Map.from_struct()
       |> Map.drop([:stacktrace])
       |> Map.put(:__struct__, error.__struct__)
       |> Map.put(:message, Exception.message(error))}
    end

    defp new_error(:speech, status, body, failure) do
      {:error,
       HTTPErrorMapping.from_response(
         :operation,
         status,
         nil,
         Old.OldOperationErrors.parse_error_body(body),
         failure: failure
       )}
    end

    defp new_error(_site, status, body, failure) do
      {:error, HTTPErrorMapping.from_response(:operation, status, nil, body, failure: failure)}
    end

    test "each moved site equals the old error for every status and body" do
      cases =
        for {site, failure} <- @sites, status <- @statuses, body <- bodies() do
          {site, failure, status, body}
        end

      count =
        compare(
          "operation errors",
          cases,
          fn {site, _failure, status, body} ->
            Old.OldOperationErrors
            |> apply(site, [%Req.Response{status: status, body: body, headers: %{"x" => ["y"]}}])
            |> comparable_error()
          end,
          fn {site, failure, status, body} ->
            comparable_error(new_error(site, status, body, failure))
          end
        )

      assert count == length(@sites) * length(@statuses) * length(bodies())

      for {_site, failure, status, body} <- cases do
        {:error, error} = new_error(:generation, status, body, failure)
        assert Exception.message(error) =~ "HTTP #{status}: #{failure}"
      end
    end
  end
end
