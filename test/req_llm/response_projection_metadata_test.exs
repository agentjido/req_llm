defmodule ReqLLM.ResponseProjectionMetadataTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response
  alias ReqLLM.Response.OutputItem

  defp response(opts) do
    struct!(
      Response,
      Map.merge(
        %{
          id: "resp_1",
          model: "test-model",
          context: Context.new([]),
          message: nil,
          provider_meta: %{}
        },
        Map.new(opts)
      )
    )
  end

  defp assistant(content, extra \\ %{}) do
    struct!(Message, Map.merge(%{role: :assistant, content: content}, extra))
  end

  describe "output_items/1 reasoning details" do
    test "projects plain-map reasoning details and skips entries without text" do
      message =
        assistant([], %{
          reasoning_details: [
            %{text: "Atom-keyed step", signature: "opaque"},
            %{"text" => "String-keyed step", "index" => 1},
            %{text: ""},
            "not a detail"
          ]
        })

      assert [first, second] = Response.output_items(response(message: message))

      assert first == %OutputItem{
               type: :thinking,
               data: "Atom-keyed step",
               metadata: %{signature: "[REDACTED]"}
             }

      assert second == %OutputItem{
               type: :thinking,
               data: "String-keyed step",
               metadata: %{"index" => 1}
             }
    end

    test "ignores content part metadata that is not a map" do
      part = %ContentPart{type: :text, text: "Hi", metadata: nil}

      assert [%OutputItem{type: :text, data: "Hi", metadata: nil}] =
               Response.output_items(response(message: assistant([part])))
    end

    test "returns no provider items when provider_meta is not a map" do
      assert Response.output_items(response(provider_meta: nil)) == []
    end
  end

  describe "call_metadata/1" do
    test "accepts a single warning string, an integer attempt count and nested timings" do
      message =
        assistant([], %{
          metadata: %{
            warnings: "seed ignored",
            attempts: 3,
            raw_finish_reason: 42,
            timings: %{total_ms: 9, phases: %{label: "only text"}, note: "x"}
          }
        })

      metadata = Response.call_metadata(response(message: message))

      assert metadata.warnings == ["seed ignored"]
      assert metadata.attempts == 3
      assert metadata.timings == %{total_ms: 9}
      refute Map.has_key?(metadata, :raw_finish_reason)
    end

    test "omits timings without numeric values" do
      message = assistant([], %{metadata: %{timings: %{label: "none"}}})

      refute Map.has_key?(Response.call_metadata(response(message: message)), :timings)
    end

    test "redacts sensitive values inside structs and tuples and tolerates unusual keys" do
      provider_meta = %{
        "tool_result" => %ReqLLM.ToolResult{metadata: %{"api_key" => "sk-secret"}},
        "pair" => {"https://example.com/a?token=abc", %{"password" => "pw"}},
        1 => "numeric key",
        "warnings" => ["leaked sk-secret"]
      }

      metadata = Response.call_metadata(response(provider_meta: provider_meta))

      assert metadata.provider_metadata["tool_result"] == %{
               content: "[REDACTED]",
               output: "[REDACTED]",
               metadata: %{"api_key" => "[REDACTED]"}
             }

      assert metadata.provider_metadata["pair"] ==
               {"https://example.com/a?token=[REDACTED]", %{"password" => "[REDACTED]"}}

      assert metadata.provider_metadata[1] == "numeric key"
      assert metadata.warnings == ["leaked [REDACTED]"]
    end
  end
end
