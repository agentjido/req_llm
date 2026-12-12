defmodule ReqLLM.Provider.ChunkAccumulatorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReqLLM.{Message, StreamChunk, ToolCall}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator

  test "the server retains one run of text and no private reasoning for message metadata" do
    chunks =
      List.duplicate(StreamChunk.text("abc"), 4096) ++
        [
          StreamChunk.thinking("private"),
          StreamChunk.meta(%{reasoning_details: [%{text: "private"}], logprobs: [:token]}),
          StreamChunk.text("end")
        ]

    acc = Enum.reduce(chunks, ChunkAccumulator.new(), &ReqLLM.StreamServer.Message.push(&2, &1))
    assert length(acc.content_events) == 1
    assert acc.text_content == []
    assert acc.thinking_content == []
    assert ChunkAccumulator.finalize_reasoning_details(acc) == []
    assert ChunkAccumulator.finalize_logprobs(acc) == []

    assert ChunkAccumulator.finalize_message(acc) ==
             chunks
             |> Enum.reduce(ChunkAccumulator.new(), &ChunkAccumulator.push(&2, &1))
             |> ChunkAccumulator.finalize_message()
  end

  describe "push/2 - text" do
    test "accumulates text content as iodata" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :content, text: "Hello, "})
        |> ChunkAccumulator.push(%StreamChunk{type: :content, text: "world!"})

      assert ChunkAccumulator.finalize_text(acc) == "Hello, world!"
    end

    test "skips empty text chunks" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :content, text: ""})

      assert ChunkAccumulator.finalize_text(acc) == ""
    end
  end

  describe "push/2 - thinking" do
    test "accumulates thinking content separately from text" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :content, text: "Answer."})
        |> ChunkAccumulator.push(%StreamChunk{type: :thinking, text: "Reasoning..."})

      assert ChunkAccumulator.finalize_text(acc) == "Answer."
      assert ChunkAccumulator.finalize_thinking(acc) == "Reasoning..."
    end
  end

  describe "finalize_ordered_content/2" do
    test "keeps images before and between merged text parts" do
      first_image = ContentPart.image(<<1>>, "image/png")
      second_image = ContentPart.image(<<2>>, "image/png")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.content_part(first_image))
        |> ChunkAccumulator.push(StreamChunk.text("First "))
        |> ChunkAccumulator.push(StreamChunk.text("caption"))
        |> ChunkAccumulator.push(StreamChunk.content_part(second_image))
        |> ChunkAccumulator.push(StreamChunk.text("Second caption"))

      assert ChunkAccumulator.finalize_ordered_content(acc) == [
               first_image,
               ContentPart.text("First caption"),
               second_image,
               ContentPart.text("Second caption")
             ]
    end
  end

  describe "finalize_ordered_content/2 - text boundaries" do
    test "keeps adjacent text with different boundaries as separate parts" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.text("Checking ", phase_meta("commentary", 0)))
        |> ChunkAccumulator.push(StreamChunk.text("logs.", phase_meta("commentary", 0)))
        |> ChunkAccumulator.push(
          StreamChunk.text("Checking events.", phase_meta("commentary", 1))
        )
        |> ChunkAccumulator.push(StreamChunk.text("Done.", phase_meta("final_answer", 2)))

      assert ChunkAccumulator.ordered_content?(acc)
      assert ChunkAccumulator.finalize_text(acc) == "Checking logs.Checking events.Done."

      assert ChunkAccumulator.finalize_ordered_content(acc) == [
               ContentPart.text("Checking logs.", %{phase: "commentary"}),
               ContentPart.text("Checking events.", %{phase: "commentary"}),
               ContentPart.text("Done.", %{phase: "final_answer"})
             ]
    end

    test "merges adjacent text without a boundary" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.text("Hello, "))
        |> ChunkAccumulator.push(StreamChunk.text("world!", %{token_count: 1}))

      refute ChunkAccumulator.ordered_content?(acc)
      assert ChunkAccumulator.finalize_ordered_content(acc) == [ContentPart.text("Hello, world!")]
    end

    test "separates bounded text from unbounded neighbours" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.text("Preamble.", phase_meta("commentary", 0)))
        |> ChunkAccumulator.push(StreamChunk.text("Plain."))

      assert ChunkAccumulator.finalize_ordered_content(acc) == [
               ContentPart.text("Preamble.", %{phase: "commentary"}),
               ContentPart.text("Plain.")
             ]
    end

    test "ignores a phase without an output index" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.text("One ", %{phase: "commentary"}))
        |> ChunkAccumulator.push(StreamChunk.text("part.", %{phase: "final_answer"}))

      refute ChunkAccumulator.ordered_content?(acc)
      assert ChunkAccumulator.finalize_ordered_content(acc) == [ContentPart.text("One part.")]
    end
  end

  describe "push/2 - tool calls" do
    test "captures tool call with provider-supplied id" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :tool_call,
            name: "get_weather",
            arguments: %{},
            metadata: %{id: "call_abc", index: 0}
          }
        )

      assert [%{id: "call_abc", name: "get_weather", index: 0}] = acc.tool_calls
    end

    test "generates UUIDv7 id when chunk metadata lacks one" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{type: :tool_call, name: "f", arguments: %{}, metadata: %{}}
        )

      [%{id: id}] = acc.tool_calls
      # UUIDv7 ids are 36 chars after the "call_" prefix
      assert String.starts_with?(id, "call_")
      assert byte_size(id) == 5 + 36
    end

    test "skips tool call chunks with no name" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{type: :tool_call, name: nil, arguments: %{}, metadata: %{}}
        )

      assert acc.tool_calls == []
    end

    test "propagates builtin? flag from chunk metadata" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :tool_call,
            name: "web_search_call",
            arguments: %{},
            metadata: %{id: "ws_1", index: 0, builtin?: true}
          }
        )

      assert [%{builtin?: true}] = acc.tool_calls
    end
  end

  describe "push/2 - meta chunks" do
    test "merges argument fragments by index as iodata" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "{\"location"}}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "\":\"SF\""}}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "}"}}
        })

      assert IO.iodata_to_binary(acc.arg_fragments[0]) == "{\"location\":\"SF\"}"
    end

    test "tracks empty argument fragments by index" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :meta,
            metadata: %{tool_call_args: %{index: 0, fragment: ""}}
          }
        )

      assert Map.has_key?(acc.arg_fragments, 0)
      assert IO.iodata_to_binary(acc.arg_fragments[0]) == ""
    end

    test "collects reasoning_details across meta chunks in arrival order" do
      details_a = %{provider: :openai, text: "first"}
      details_b = %{provider: :openai, text: "second"}

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{reasoning_details: [details_a]}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{reasoning_details: [details_b]}
        })

      assert ChunkAccumulator.finalize_reasoning_details(acc) == [details_a, details_b]
    end

    test "collects logprobs across meta chunks in arrival order" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{logprobs: [%{token: "a"}, %{token: "b"}]}
        })

      assert ChunkAccumulator.finalize_logprobs(acc) == [%{token: "a"}, %{token: "b"}]
    end

    test "collects annotations across meta chunks in arrival order" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{annotations: [%{n: 1}]}})
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{annotations: [%{n: 2}]}})
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}})

      assert ChunkAccumulator.finalize_annotations(acc) == [%{n: 1}, %{n: 2}]
    end

    test "drops exact duplicate annotations while preserving order" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{annotations: [%{n: 1}]}})
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{annotations: [%{n: 2}, %{n: 1}]}
        })

      assert ChunkAccumulator.finalize_annotations(acc) == [%{n: 1}, %{n: 2}]
    end

    test "ignores meta chunks without annotations" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}})

      assert ChunkAccumulator.finalize_annotations(acc) == []
    end
  end

  describe "finalize_tool_calls_for_response/1" do
    test "reconstructs args when the first chunk carries the opening brace (llama.cpp/vLLM)" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{id: "call_1", index: 0, raw_arguments: "{", invalid_arguments: true}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "\"city\":\"NYC\""}}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "}"}}
        })

      assert [
               %{id: "call_1", name: "get_weather", arguments: %{"city" => "NYC"}}
             ] = ChunkAccumulator.finalize_tool_calls_for_response(acc)
    end

    test "drops the leading fragment's argument flags when the fragments decode to an object" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{
            id: "call_1",
            index: 0,
            raw_arguments: "{",
            invalid_arguments: true,
            unparseable_arguments: true,
            thought_signature: "sig_123"
          }
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: ~s("city":"NYC"})}}
        })

      assert [%{arguments: %{"city" => "NYC"}, metadata: metadata}] =
               ChunkAccumulator.finalize_tool_calls_for_response(acc)

      assert metadata == %{thought_signature: "sig_123"}
    end

    test "flags argument fragments that decode to a non-object value" do
      empty = %{raw_arguments: "", invalid_arguments: true, unparseable_arguments: true}
      bracket = %{raw_arguments: "[", invalid_arguments: true, unparseable_arguments: true}
      name_only = %{expects_arg_fragments: true}

      cases = [
        {empty, ["null"], "null", nil},
        {empty, [~s("NYC")], ~s("NYC"), "NYC"},
        {bracket, [~s("NYC"])], ~s(["NYC"]), ["NYC"]},
        {name_only, ["null"], "null", nil},
        {name_only, ["4", "2"], "42", 42}
      ]

      for {opening, fragments, json, decoded} <- cases do
        acc =
          Enum.reduce(
            fragments,
            ChunkAccumulator.push(ChunkAccumulator.new(), %StreamChunk{
              type: :tool_call,
              name: "get_weather",
              arguments: %{},
              metadata: Map.merge(%{id: "call_1", index: 0}, opening)
            }),
            fn fragment, acc ->
              ChunkAccumulator.push(acc, %StreamChunk{
                type: :meta,
                metadata: %{tool_call_args: %{index: 0, fragment: fragment}}
              })
            end
          )

        assert [%{arguments: ^decoded, metadata: metadata}] =
                 ChunkAccumulator.finalize_tool_calls_for_response(acc)

        assert metadata == %{
                 invalid_arguments: true,
                 raw_arguments: json,
                 decoded_arguments: decoded
               }
      end
    end

    test "decodes argument fragments and drops :index" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{id: "call_1", index: 0}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: ~s({"city":"NYC"})}}
        })

      assert [
               %{id: "call_1", name: "get_weather", arguments: %{"city" => "NYC"}}
             ] = ChunkAccumulator.finalize_tool_calls_for_response(acc)
    end

    test "falls back to raw arguments when fragments fail to decode" do
      attach_args_lost_handler("call_invalid_json")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{"raw" => "args"},
          metadata: %{id: "call_invalid_json", index: 0}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "not-json"}}
        })

      assert [
               %{
                 arguments: %{"raw" => "args"},
                 metadata: %{error: {:args_lost, :json_decode_error}}
               }
             ] =
               ChunkAccumulator.finalize_tool_calls_for_response(acc)

      assert_receive {:args_lost, "call_invalid_json", %{count: 1}, %{reason: :json_decode_error}}
    end

    test "does not log raw argument fragment content when JSON decode fails" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_secret",
          arguments: %{},
          metadata: %{id: "call_secret", index: 0}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: ~s({"token":"secret-value")}}
        })

      log =
        capture_log(fn ->
          ChunkAccumulator.finalize_tool_calls_for_response(acc)
        end)

      assert log =~ "reason=json_decode_error"
      assert log =~ "tool_call_id=call_secret"
      assert log =~ "json_bytes="
      refute log =~ "secret-value"
    end

    test "does not mark direct arguments as missing fragments" do
      attach_args_lost_handler("call_direct_args")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{"city" => "NYC"},
          metadata: %{id: "call_direct_args", index: 0}
        })

      assert [%{arguments: %{"city" => "NYC"}} = tool_call] =
               ChunkAccumulator.finalize_tool_calls_for_response(acc)

      refute Map.has_key?(tool_call, :metadata)
      refute_received {:args_lost, "call_direct_args", _, _}
    end

    test "preserves non-control tool metadata" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "search",
          arguments: %{"query" => "docs"},
          metadata: %{
            id: "call_meta",
            index: 0,
            builtin?: true,
            done_at_unix_nano: 123,
            thought_signature: "sig_123",
            raw_arguments: ~s({"query":"docs"})
          }
        })

      assert [
               %{
                 builtin?: true,
                 metadata: %{
                   thought_signature: "sig_123",
                   raw_arguments: ~s({"query":"docs"})
                 }
               } = tool_call
             ] = ChunkAccumulator.finalize_tool_calls_for_response(acc)

      refute Map.has_key?(tool_call.metadata, :id)
      refute Map.has_key?(tool_call.metadata, :index)
      refute Map.has_key?(tool_call.metadata, :builtin?)
      refute Map.has_key?(tool_call.metadata, :done_at_unix_nano)
    end

    test "marks missing expected argument fragments" do
      attach_args_lost_handler("call_missing_fragments")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{id: "call_missing_fragments", index: 0, start: true}
        })

      assert [%{metadata: %{error: {:args_lost, :missing_fragments}}}] =
               ChunkAccumulator.finalize_tool_calls_for_response(acc)

      assert_receive {:args_lost, "call_missing_fragments", %{count: 1},
                      %{reason: :missing_fragments}}
    end

    test "does not mark empty expected argument fragments as missing" do
      attach_args_lost_handler("call_empty_fragments")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "test_tool",
          arguments: %{},
          metadata: %{id: "call_empty_fragments", index: 0, start: true}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: ""}}
        })

      assert [%{arguments: %{}} = tool_call] =
               ChunkAccumulator.finalize_tool_calls_for_response(acc)

      refute Map.has_key?(tool_call, :metadata)
      refute_received {:args_lost, "call_empty_fragments", _, _}
    end

    test "returns [] for empty accumulator" do
      assert ChunkAccumulator.finalize_tool_calls_for_response(ChunkAccumulator.new()) == []
    end
  end

  describe "finalize_message/1" do
    test "returns nil for empty accumulator" do
      refute ChunkAccumulator.finalize_message(ChunkAccumulator.new())
    end

    test "builds an assistant message with text content" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :content, text: "Hi!"})

      assert %Message{
               role: :assistant,
               content: [%ContentPart{type: :text, text: "Hi!"}],
               tool_calls: nil,
               reasoning_details: nil
             } = ChunkAccumulator.finalize_message(acc)
    end

    test "builds an assistant message with generated image content" do
      image = ContentPart.image(<<1, 2, 3>>, "image/png")

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.content_part(image))

      assert ChunkAccumulator.finalize_content_parts(acc) == [image]

      assert %Message{
               role: :assistant,
               content: [^image],
               tool_calls: nil
             } = ChunkAccumulator.finalize_message(acc)
    end

    test "builds assistant message with tool calls as ToolCall structs" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{id: "call_1", index: 0}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: ~s({"city":"SF"})}}
        })

      assert %Message{role: :assistant, content: [], tool_calls: [tool_call]} =
               ChunkAccumulator.finalize_message(acc)

      assert %ToolCall{id: "call_1", function: %{name: "get_weather"}} = tool_call
      refute ToolCall.builtin?(tool_call)
    end

    test "reconstructs tool call args from raw leading argument fragments" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :tool_call,
          name: "get_weather",
          arguments: %{},
          metadata: %{id: "call_1", index: 0, raw_arguments: "{", invalid_arguments: true}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "\"city\":\"NYC\""}}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{tool_call_args: %{index: 0, fragment: "}"}}
        })

      assert %Message{tool_calls: [tool_call]} = ChunkAccumulator.finalize_message(acc)
      assert %ToolCall{function: %{arguments: arguments}} = tool_call
      assert Jason.decode!(arguments) == %{"city" => "NYC"}
    end

    test "preserves builtin flag on emitted ToolCall struct" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :tool_call,
            name: "web_search_call",
            arguments: %{"query" => "elixir"},
            metadata: %{id: "ws_1", index: 0, builtin?: true}
          }
        )

      assert %Message{tool_calls: [tool_call]} = ChunkAccumulator.finalize_message(acc)
      assert ToolCall.builtin?(tool_call)
    end

    test "preserves non-control metadata on emitted ToolCall struct" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :tool_call,
            name: "search",
            arguments: %{"query" => "docs"},
            metadata: %{
              id: "call_meta",
              index: 0,
              thought_signature: "sig_123",
              done_at_unix_nano: 123
            }
          }
        )

      assert %Message{tool_calls: [tool_call]} = ChunkAccumulator.finalize_message(acc)
      assert ToolCall.metadata(tool_call) == %{thought_signature: "sig_123"}
    end
  end

  describe "reduce/2" do
    test "is equivalent to repeated push/2 calls" do
      chunks = [
        %StreamChunk{type: :content, text: "Hello "},
        %StreamChunk{type: :content, text: "world"},
        %StreamChunk{
          type: :tool_call,
          name: "f",
          arguments: %{},
          metadata: %{id: "c1", index: 0}
        }
      ]

      via_reduce = ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks)
      via_push = Enum.reduce(chunks, ChunkAccumulator.new(), &ChunkAccumulator.push(&2, &1))

      assert via_reduce.text_content == via_push.text_content
      assert via_reduce.tool_calls == via_push.tool_calls
    end
  end

  describe "push/2 - finish_reason from meta" do
    test "captures finish_reason from a single meta chunk" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}}
        )

      assert ChunkAccumulator.finalize_finish_reason(acc) == "stop"
    end

    test "latest finish_reason wins across multiple meta chunks" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}})
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{finish_reason: "tool_calls"}
        })

      assert ChunkAccumulator.finalize_finish_reason(acc) == "tool_calls"
    end

    test "nil finish_reason in meta does not overwrite an earlier value" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}})
        |> ChunkAccumulator.push(%StreamChunk{type: :meta, metadata: %{finish_reason: nil}})

      assert ChunkAccumulator.finalize_finish_reason(acc) == "stop"
    end

    test "returns nil when no meta chunk surfaced a finish_reason" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{type: :content, text: "hi"}
        )

      assert ChunkAccumulator.finalize_finish_reason(acc) == nil
    end
  end

  describe "push/2 - usage from meta" do
    test "captures usage from a single meta chunk and recomputes totals" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :meta,
            metadata: %{usage: %{input_tokens: 10, output_tokens: 20}}
          }
        )

      usage = ChunkAccumulator.finalize_usage(acc)
      assert usage.input_tokens == 10
      assert usage.output_tokens == 20
      assert usage.total_tokens == 30
    end

    test "merges cumulative usage across meta chunks (max wins per field)" do
      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{usage: %{input_tokens: 5, output_tokens: 5}}
        })
        |> ChunkAccumulator.push(%StreamChunk{
          type: :meta,
          metadata: %{usage: %{input_tokens: 10, output_tokens: 20}}
        })

      usage = ChunkAccumulator.finalize_usage(acc)
      assert usage.input_tokens == 10
      assert usage.output_tokens == 20
      assert usage.total_tokens == 30
    end

    test "preserves tool-use input tokens and the provider total" do
      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{
            type: :meta,
            metadata: %{
              usage: %{
                input_tokens: 31,
                output_tokens: 150,
                tool_use_input_tokens: 73,
                total_tokens: 254
              }
            }
          }
        )

      usage = ChunkAccumulator.finalize_usage(acc)
      assert usage.input_tokens == 31
      assert usage.output_tokens == 150
      assert usage.tool_use_input_tokens == 73
      assert usage.total_tokens == 254
    end

    test "returns nil when no meta chunk surfaced usage" do
      acc =
        ChunkAccumulator.push(ChunkAccumulator.new(), %StreamChunk{type: :content, text: "hi"})

      assert ChunkAccumulator.finalize_usage(acc) == nil
    end
  end

  describe "order preservation under O(1) prepend" do
    test "finalize_tool_calls_for_response yields tool calls in arrival order" do
      chunks =
        for i <- 0..49 do
          %StreamChunk{
            type: :tool_call,
            name: "f_#{i}",
            arguments: %{},
            metadata: %{id: "call_#{i}", index: i}
          }
        end

      result =
        chunks
        |> Enum.reduce(ChunkAccumulator.new(), &ChunkAccumulator.push(&2, &1))
        |> ChunkAccumulator.finalize_tool_calls_for_response()

      assert length(result) == 50
      assert Enum.map(result, & &1.id) == Enum.map(0..49, &"call_#{&1}")
    end

    test "finalize_message returns tool calls in arrival order" do
      chunks =
        for i <- 0..9 do
          %StreamChunk{
            type: :tool_call,
            name: "f_#{i}",
            arguments: %{},
            metadata: %{id: "call_#{i}", index: i}
          }
        end

      acc = Enum.reduce(chunks, ChunkAccumulator.new(), &ChunkAccumulator.push(&2, &1))
      message = ChunkAccumulator.finalize_message(acc)

      assert Enum.map(message.tool_calls, & &1.id) == Enum.map(0..9, &"call_#{&1}")
    end

    test "reasoning_details across many meta chunks stay ordered" do
      acc =
        Enum.reduce(0..19, ChunkAccumulator.new(), fn i, acc ->
          ChunkAccumulator.push(acc, %StreamChunk{
            type: :meta,
            metadata: %{reasoning_details: [%{idx: i}]}
          })
        end)

      assert ChunkAccumulator.finalize_reasoning_details(acc) ==
               Enum.map(0..19, &%{idx: &1})
    end

    test "logprobs from a single meta chunk stay ordered" do
      tokens = Enum.map(0..9, &%{idx: &1})

      acc =
        ChunkAccumulator.push(
          ChunkAccumulator.new(),
          %StreamChunk{type: :meta, metadata: %{logprobs: tokens}}
        )

      assert ChunkAccumulator.finalize_logprobs(acc) == tokens
    end
  end

  defp attach_args_lost_handler(call_id) do
    test_pid = self()
    handler_id = {__MODULE__, test_pid, call_id}

    :ok =
      :telemetry.attach(
        handler_id,
        [:req_llm, :tool_call_args_lost],
        fn _event, measurements, metadata, {pid, expected_call_id} ->
          if metadata.tool_call_id == expected_call_id do
            send(pid, {:args_lost, expected_call_id, measurements, metadata})
          end
        end,
        {test_pid, call_id}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  describe "push/2 - stream-only content parts" do
    test "skips content parts flagged stream_only? and keeps the rest" do
      preview = %ContentPart{
        type: :image,
        data: "preview",
        media_type: "image/png",
        metadata: %{partial?: true}
      }

      final = %ContentPart{
        type: :image,
        data: "final",
        media_type: "image/png",
        metadata: %{partial?: false}
      }

      acc =
        ChunkAccumulator.new()
        |> ChunkAccumulator.push(StreamChunk.content_part(preview, %{stream_only?: true}))
        |> ChunkAccumulator.push(StreamChunk.content_part(final))

      assert ChunkAccumulator.finalize_content_parts(acc) == [final]
      assert %Message{content: [^final]} = ChunkAccumulator.finalize_message(acc)
    end
  end

  defp phase_meta(phase, output_index), do: %{phase: phase, output_index: output_index}
end
