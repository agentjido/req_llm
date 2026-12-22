defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamingDecoderToolCallsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.ResponseBuilder
  alias ReqLLM.StreamChunk

  @model_id "google:gemini-4-hydrogen"

  describe "stateful SSE decoding and flush" do
    test "truncated function_call streams never emit empty-args ToolCalls or :tool_calls" do
      {:ok, model} = ReqLLM.model(@model_id)

      for partial_json <- [~s({"amount": 100, "to":), ~s({"amount": 100)] do
        trunc_events = [
          %{
            event: "interaction.created",
            data: %{
              "event_type" => "interaction.created",
              "interaction" => %{"id" => "int_trunc_fc", "status" => "in_progress"}
            }
          },
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 0,
              "step" => %{"type" => "function_call", "id" => "fc_trunc", "name" => "transfer"}
            }
          },
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{"type" => "arguments_delta", "arguments" => partial_json}
            }
          }
        ]

        {chunks, state} =
          Enum.reduce(trunc_events, {[], Google.init_stream_state(model)}, fn ev, {acc, st} ->
            {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
            {acc ++ new_chunks, next_st}
          end)

        {flushed, _} = Google.flush_stream_state(model, state)
        all_chunks = chunks ++ flushed

        refute Enum.any?(all_chunks, &match?(%StreamChunk{type: :tool_call}, &1))
        meta = List.last(all_chunks)
        assert meta.metadata[:finish_reason] != :tool_calls

        {:ok, built} =
          ResponseBuilder.build_response(
            all_chunks,
            meta.metadata,
            context: Context.new([Context.user("Send")]),
            model: model
          )

        assert built.finish_reason == :incomplete
        assert built.message.tool_calls == nil
      end
    end

    test "incomplete terminal status after completed function_call keeps :incomplete" do
      {:ok, model} = ReqLLM.model(@model_id)

      failed_after_fc_events = [
        %{
          event: "interaction.created",
          data: %{
            "event_type" => "interaction.created",
            "interaction" => %{"id" => "int_fail_fc", "status" => "in_progress"}
          }
        },
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{"type" => "function_call", "id" => "fc_ok", "name" => "lookup"}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "arguments_delta", "arguments" => ~s({"q":"elixir"})}
          }
        },
        %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => 0}},
        %{
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{"id" => "int_fail_fc", "status" => "incomplete"}
          }
        }
      ]

      {fc_chunks, _} =
        Enum.reduce(failed_after_fc_events, {[], Google.init_stream_state(model)}, fn ev,
                                                                                      {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert List.last(fc_chunks).metadata[:finish_reason] == :incomplete
    end

    test "tracks interaction ID across stateful and stateless function steps" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model)

      {c1, s1} =
        Google.decode_stream_event(
          %{
            event: "interaction.created",
            data: %{"interaction" => %{"id" => "int_hdr_only"}}
          },
          model,
          init
        )

      assert [%StreamChunk{type: :meta, metadata: %{response_id: "int_hdr_only"}}] = c1

      {c2, s2} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "index" => 0,
              "step" => %{
                "type" => "function_result",
                "call_id" => "c_prev",
                "name" => "tool_x",
                "result" => "ok"
              }
            }
          },
          model,
          s1
        )

      assert c2 == []

      {c3, s3} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "index" => 1,
              "step" => %{
                "type" => "function_call",
                "name" => "follow_up",
                "arguments" => %{"x" => 1}
              }
            }
          },
          model,
          s2
        )

      assert [%StreamChunk{type: :tool_call, metadata: %{id: "call_int_hdr_only_1"}}] = c3
      assert s3.terminated? == false

      assert [] =
               Google.decode_stream_event(
                 %{
                   event: "step.stop",
                   data: %{
                     "index" => 0,
                     "step" => %{
                       "type" => "function_result",
                       "call_id" => "c1",
                       "name" => "t",
                       "result" => "done"
                     }
                   }
                 },
                 model
               )

      assert [%StreamChunk{type: :tool_call, metadata: %{id: "call_2"}}] =
               Google.decode_stream_event(
                 %{
                   event: "step.stop",
                   data: %{
                     "index" => 2,
                     "step" => %{"type" => "function_call", "name" => "t2", "arguments" => %{}}
                   }
                 },
                 model
               )
    end

    test "slices completed snapshot steps to current turn after prior tool results" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model)

      {done_chunks, _final_s} =
        Google.decode_stream_event(
          %{
            event: "interaction.completed",
            data: %{
              "interaction" => %{
                "id" => "int_hdr_only",
                "status" => "completed",
                "steps" => [
                  %{"type" => "user_input", "content" => "Hi"},
                  %{
                    "type" => "function_call",
                    "id" => "call_prev_done",
                    "name" => "old_fn",
                    "arguments" => %{}
                  },
                  %{
                    "type" => "function_result",
                    "call_id" => "call_prev_done",
                    "name" => "old_fn",
                    "result" => "42"
                  },
                  %{
                    "type" => "model_output",
                    "content" => [%{"type" => "text", "text" => "Final streamed reply"}]
                  }
                ]
              }
            }
          },
          model,
          init
        )

      terminal_meta = List.last(done_chunks).metadata
      assert terminal_meta[:finish_reason] == :stop

      assert terminal_meta[:google_interactions_steps] == [
               %{
                 "type" => "model_output",
                 "content" => [%{"type" => "text", "text" => "Final streamed reply"}]
               }
             ]
    end

    test "decodes mid-step resume function_call and ignores unnamed partial calls" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      {[], s_delta} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{"type" => "arguments_delta", "arguments" => ~s({"city":"SF"})}
            }
          },
          model,
          init
        )

      {fc_chunks, s_fc_stop} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => %{"type" => "function_call", "id" => "fc_resumed", "name" => "weather"}
            }
          },
          model,
          s_delta
        )

      assert [
               %StreamChunk{
                 type: :tool_call,
                 name: "weather",
                 arguments: %{"city" => "SF"},
                 metadata: %{id: "fc_resumed"}
               }
             ] = fc_chunks

      assert s_fc_stop.completed_steps[0]["name"] == "weather"

      {nil_fc_chunks, s_nil_fc} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{"event_type" => "step.stop", "index" => 1}
          },
          model,
          s_delta
          |> put_in([:steps, 1], %{"type" => "function_call", "_arg_chunks" => [~s({"a":1})]})
        )

      assert nil_fc_chunks == []
      refute Map.has_key?(s_nil_fc.completed_steps, 1)
    end

    test "decodes mid-step resume function_call with last_event_id and complete stop args" do
      {:ok, model} = ReqLLM.model(@model_id)

      init_resumed =
        Google.init_stream_state(model,
          google_api: :interactions,
          last_event_id: "evt_mid"
        )

      {_, mid_fc_1} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{"type" => "arguments_delta", "arguments" => ~s("NYC"})}
            }
          },
          model,
          init_resumed
        )

      {fc_chunks, _} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => %{
                "type" => "function_call",
                "id" => "fc_mid",
                "name" => "get_weather",
                "arguments" => %{"city" => "NYC"}
              }
            }
          },
          model,
          mid_fc_1
        )

      assert [%StreamChunk{type: :tool_call, name: "get_weather", arguments: %{"city" => "NYC"}}] =
               fc_chunks
    end
  end
end
