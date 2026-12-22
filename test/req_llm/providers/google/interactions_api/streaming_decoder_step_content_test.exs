defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamingDecoderStepContentTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.ResponseBuilder
  alias ReqLLM.StreamChunk

  @model_id "google:gemini-4-hydrogen"

  describe "stateful SSE decoding and flush" do
    test "replaces partial resumed model_output with full completed snapshot" do
      {:ok, model} = ReqLLM.model(@model_id)

      init_resumed =
        Google.init_stream_state(model,
          google_api: :interactions,
          last_event_id: "evt_mid"
        )

      {_, mid_text_1} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 0,
              "step" => %{"type" => "model_output"}
            }
          },
          model,
          init_resumed
        )

      {_, mid_text_2} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{"type" => "text", "text" => "partial."}
            }
          },
          model,
          mid_text_1
        )

      {_, mid_text_3} =
        Google.decode_stream_event(
          %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => 0}},
          model,
          mid_text_2
        )

      {mid_done_chunks, _} =
        Google.decode_stream_event(
          %{
            event: "interaction.completed",
            data: %{
              "event_type" => "interaction.completed",
              "interaction" => %{
                "id" => "int_mid_single",
                "status" => "completed",
                "steps" => [
                  %{
                    "type" => "model_output",
                    "content" => [%{"type" => "text", "text" => "Full answer, not partial."}]
                  }
                ]
              }
            }
          },
          model,
          mid_text_3
        )

      assert List.last(mid_done_chunks).metadata[:google_interactions_steps] == [
               %{
                 "type" => "model_output",
                 "content" => [%{"type" => "text", "text" => "Full answer, not partial."}]
               }
             ]
    end

    test "merges deltas when step.start arrives out of order after step.delta" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, s_ooo1} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 2,
              "delta" => %{"type" => "text", "text" => "World"}
            }
          },
          model,
          init
        )

      {_, s_ooo2} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 2,
              "step" => %{
                "type" => "model_output",
                "content" => [%{"type" => "text", "text" => "Hello "}]
              }
            }
          },
          model,
          s_ooo1
        )

      {_, s_ooo3} =
        Google.decode_stream_event(
          %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => 2}},
          model,
          s_ooo2
        )

      assert s_ooo3.completed_steps[2] == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "Hello World"}]
             }
    end

    test "coalesces consecutive thought_summary deltas and avoids stop duplication" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, s_t1} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
          },
          model,
          init
        )

      {_, s_t2} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{
                "type" => "thought_summary",
                "content" => %{"type" => "text", "text" => "Plan A "}
              }
            }
          },
          model,
          s_t1
        )

      {_, s_t3} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{
                "type" => "thought_summary",
                "content" => %{"type" => "text", "text" => "Plan B"}
              }
            }
          },
          model,
          s_t2
        )

      {_, s_t4} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{"event_type" => "step.stop", "index" => 0}
          },
          model,
          s_t3
        )

      assert s_t4.completed_steps[0]["summary"] == [
               %{"type" => "text", "text" => "Plan A Plan B"}
             ]

      {[], td1} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
          },
          model,
          init
        )

      {_, td2} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{
                "type" => "thought_summary",
                "content" => %{"type" => "text", "text" => "Echoed"}
              }
            }
          },
          model,
          td1
        )

      {_, td3} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => %{
                "type" => "thought",
                "summary" => [%{"type" => "text", "text" => "Echoed"}]
              }
            }
          },
          model,
          td2
        )

      assert td3.completed_steps[0]["summary"] == [%{"type" => "text", "text" => "Echoed"}]
    end

    test "preserves step.stop-carried thought summary, signature, and model_output content" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model)

      {[], s1} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
          },
          model,
          init
        )

      {t_stop_chunks, s2} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => %{
                "type" => "thought",
                "summary" => [%{"type" => "text", "text" => "Stop-only thought"}],
                "signature" => "sig_stop_thought"
              }
            }
          },
          model,
          s1
        )

      assert [
               %StreamChunk{
                 type: :thinking,
                 text: "Stop-only thought",
                 metadata: %{signature: "sig_stop_thought"}
               }
             ] = t_stop_chunks

      assert s2.completed_steps[0] == %{
               "type" => "thought",
               "signature" => "sig_stop_thought",
               "summary" => [%{"type" => "text", "text" => "Stop-only thought"}]
             }

      {[], s3} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 1,
              "step" => %{"type" => "model_output"}
            }
          },
          model,
          s2
        )

      {m_stop_chunks, s4} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 1,
              "step" => %{
                "type" => "model_output",
                "content" => [
                  %{
                    "type" => "text",
                    "text" => "Stop-only answer",
                    "annotations" => [%{"id" => "ann_stop"}]
                  }
                ]
              }
            }
          },
          model,
          s3
        )

      assert [%StreamChunk{type: :content_part}] = m_stop_chunks
      assert s4.rev_annotations == [%{"id" => "ann_stop"}]

      assert s4.completed_steps[1] == %{
               "type" => "model_output",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "Stop-only answer",
                   "annotations" => [%{"id" => "ann_stop"}]
                 }
               ]
             }
    end

    test "attaches flat thought_summary and stream signatures to steps" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, s1} =
        Google.decode_stream_event(
          %{
            event: "interaction.created",
            data: %{
              "event_type" => "interaction.created",
              "interaction" => %{"id" => "int_sig", "status" => "in_progress"}
            }
          },
          model,
          init
        )

      {[], s2} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
          },
          model,
          s1
        )

      {flat_chunks, s3} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 0,
              "delta" => %{"type" => "thought_summary", "text" => "Flat thinking"}
            }
          },
          model,
          s2
        )

      assert [%StreamChunk{type: :thinking, text: "Flat thinking"}] = flat_chunks

      {[], s4} =
        Google.decode_stream_event(
          %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => 0}},
          model,
          s3
        )

      {[], s5} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 1,
              "step" => %{"type" => "function_call", "name" => "lookup"}
            }
          },
          model,
          s4
        )

      {[], s6} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 1,
              "delta" => %{"type" => "thought_signature", "signature" => "sig_fc_stream"}
            }
          },
          model,
          s5
        )

      {fc_chunks, s7} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 1,
              "step" => %{
                "type" => "function_call",
                "name" => "lookup",
                "arguments" => %{"q" => "ok"}
              }
            }
          },
          model,
          s6
        )

      assert [
               %StreamChunk{
                 type: :tool_call,
                 metadata: %{id: "call_int_sig_1", signature: "sig_fc_stream"}
               }
             ] = fc_chunks

      assert s7.completed_steps[1]["id"] == "call_int_sig_1"
      assert s7.completed_steps[1]["signature"] == "sig_fc_stream"

      {[], s8} =
        Google.decode_stream_event(
          %{
            event: "step.start",
            data: %{
              "event_type" => "step.start",
              "index" => 2,
              "step" => %{"type" => "model_output"}
            }
          },
          model,
          s7
        )

      {_, s9} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 2,
              "delta" => %{"type" => "text", "text" => "Done"}
            }
          },
          model,
          s8
        )

      {[], s10} =
        Google.decode_stream_event(
          %{
            event: "step.delta",
            data: %{
              "event_type" => "step.delta",
              "index" => 2,
              "delta" => %{"type" => "thought_signature", "signature" => "sig_mo_stream"}
            }
          },
          model,
          s9
        )

      {[], s11} =
        Google.decode_stream_event(
          %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => 2}},
          model,
          s10
        )

      assert s11.completed_steps[2]["signature"] == "sig_mo_stream"

      {completed_chunks, s12} =
        Google.decode_stream_event(
          %{
            event: "interaction.completed",
            data: %{
              "event_type" => "interaction.completed",
              "interaction" => %{"id" => "int_sig"}
            }
          },
          model,
          s11
        )

      assert List.last(completed_chunks).metadata[:finish_reason] == :tool_calls
      assert List.last(completed_chunks).metadata[:finish_reason_raw] == "completed"

      {dup_chunks, ^s12} =
        Google.decode_stream_event(
          %{
            event: "interaction.status_update",
            data: %{"event_type" => "interaction.status_update", "status" => "completed"}
          },
          model,
          s12
        )

      assert dup_chunks == []
    end

    test "replaces empty step.start text with model_output stop content and annotations" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      empty_start_events = [
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [%{"type" => "text", "text" => ""}]
            }
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "Stop text",
                  "annotations" => [%{"id" => "ann_empty_start"}]
                }
              ]
            }
          }
        }
      ]

      {empty_start_chunks, empty_start_state} =
        Enum.reduce(empty_start_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert [%StreamChunk{type: :content_part}] = empty_start_chunks
      assert empty_start_state.rev_annotations == [%{"id" => "ann_empty_start"}]

      assert empty_start_state.completed_steps[0] == %{
               "type" => "model_output",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "Stop text",
                   "annotations" => [%{"id" => "ann_empty_start"}]
                 }
               ]
             }
    end

    test "merges streamed text deltas with model_output stop annotations and media" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      delta_plus_stop_events = [
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{"type" => "model_output"}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "text", "text" => "Streamed "}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "text", "text" => "answer"}
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "Streamed answer",
                  "annotations" => [%{"id" => "ann_stop"}]
                },
                %{
                  "type" => "image",
                  "uri" => "https://example.com/chart.png",
                  "mime_type" => "image/png"
                }
              ]
            }
          }
        },
        %{
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{"id" => "int_mo_stop", "status" => "completed"}
          }
        }
      ]

      {mo_chunks, mo_state} =
        Enum.reduce(delta_plus_stop_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert mo_state.completed_steps[0] == %{
               "type" => "model_output",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "Streamed answer",
                   "annotations" => [%{"id" => "ann_stop"}]
                 },
                 %{
                   "type" => "image",
                   "uri" => "https://example.com/chart.png",
                   "mime_type" => "image/png"
                 }
               ]
             }

      {:ok, mo_built} =
        ResponseBuilder.build_response(
          mo_chunks,
          List.last(mo_chunks).metadata,
          context: Context.new([Context.user("Hi")]),
          model: model
        )

      assert ReqLLM.Response.text(mo_built) == "Streamed answer"
      assert ReqLLM.Response.annotations(mo_built) == [%{"id" => "ann_stop"}]

      assert Enum.any?(
               mo_built.message.content,
               &match?(%ContentPart{type: :image_url, url: "https://example.com/chart.png"}, &1)
             )
    end

    test "prefers step.stop type over earlier thought_signature delta on call and output" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      sig_first_fc_events = [
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "thought_signature", "signature" => "sig_fc"}
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "function_call",
              "id" => "fc_no_start",
              "name" => "lookup",
              "arguments" => %{"q" => "elixir"}
            }
          }
        }
      ]

      {fc_chunks, fc_state} =
        Enum.reduce(sig_first_fc_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert [
               %StreamChunk{
                 type: :tool_call,
                 name: "lookup",
                 arguments: %{"q" => "elixir"},
                 metadata: %{id: "fc_no_start", index: 0, signature: "sig_fc"}
               }
             ] = fc_chunks

      assert fc_state.completed_steps[0] == %{
               "type" => "function_call",
               "id" => "fc_no_start",
               "name" => "lookup",
               "arguments" => %{"q" => "elixir"},
               "signature" => "sig_fc"
             }

      sig_first_mo_events = [
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "thought_signature", "signature" => "sig_mo"}
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [%{"type" => "text", "text" => "After sig"}]
            }
          }
        }
      ]

      {sig_mo_chunks, sig_mo_state} =
        Enum.reduce(sig_first_mo_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert [%StreamChunk{type: :content, text: "After sig"}] = sig_mo_chunks

      assert sig_mo_state.completed_steps[0] == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "After sig"}],
               "signature" => "sig_mo"
             }
    end

    test "recovers thought summary from step.stop after empty delta or empty start" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      empty_thought_delta_events = [
        %{
          event: "step.start",
          data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "thought_summary", "text" => ""}
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "thought",
              "summary" => [%{"type" => "text", "text" => "Stop summary after empty delta"}]
            }
          }
        }
      ]

      {etd_chunks, _} =
        Enum.reduce(empty_thought_delta_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert [%StreamChunk{type: :thinking, text: "Stop summary after empty delta"}] = etd_chunks

      empty_thought_start_events = [
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{
              "type" => "thought",
              "summary" => [%{"type" => "text", "text" => ""}]
            }
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "thought",
              "summary" => [%{"type" => "text", "text" => "Stop summary after empty start"}]
            }
          }
        }
      ]

      {ets_chunks, _} =
        Enum.reduce(empty_thought_start_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert [%StreamChunk{type: :thinking, text: "Stop summary after empty start"}] = ets_chunks
    end

    test "deduplicates delta media and preserves step.stop-only text annotations" do
      {:ok, model} = ReqLLM.model(@model_id)
      init = Google.init_stream_state(model, google_api: :interactions)

      dedup_stop_events = [
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{"type" => "model_output"}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "text", "text" => "Lead", "annotations" => [%{"id" => "a1"}]}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{
              "type" => "image",
              "data" => Base.encode64(<<4, 5, 6>>),
              "mime_type" => "image/png"
            }
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [
                %{
                  "type" => "text",
                  "text" => "Lead",
                  "annotations" => [%{"id" => "a1"}, %{"id" => "a2"}]
                },
                %{
                  "type" => "image",
                  "data" => Base.encode64(<<4, 5, 6>>),
                  "mime_type" => "image/png"
                }
              ]
            }
          }
        },
        %{
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{"id" => "int_dedup_stop", "status" => "completed"}
          }
        }
      ]

      {dedup_chunks, _} =
        Enum.reduce(dedup_stop_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert Enum.count(dedup_chunks, &(&1.type == :content_part)) == 1

      {:ok, dedup_built} =
        ResponseBuilder.build_response(
          dedup_chunks,
          List.last(dedup_chunks).metadata,
          context: Context.new([Context.user("Hi")]),
          model: model
        )

      assert ReqLLM.Response.annotations(dedup_built) == [%{"id" => "a1"}, %{"id" => "a2"}]

      ann_only_stop_events = [
        %{
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 0,
            "step" => %{"type" => "model_output"}
          }
        },
        %{
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "text", "text" => "Streamed"}
          }
        },
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "model_output",
              "content" => [
                %{"type" => "text", "text" => "", "annotations" => [%{"id" => "ann_only"}]}
              ]
            }
          }
        }
      ]

      {ann_only_chunks, ann_only_state} =
        Enum.reduce(ann_only_stop_events, {[], init}, fn ev, {acc, st} ->
          {new_chunks, next_st} = Google.decode_stream_event(ev, model, st)
          {acc ++ new_chunks, next_st}
        end)

      assert ann_only_state.rev_annotations == [%{"id" => "ann_only"}]

      assert Enum.any?(
               ann_only_chunks,
               &match?(
                 %StreamChunk{type: :meta, metadata: %{annotations: [%{"id" => "ann_only"}]}},
                 &1
               )
             )

      assert ann_only_state.completed_steps[0] == %{
               "type" => "model_output",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "Streamed",
                   "annotations" => [%{"id" => "ann_only"}]
                 }
               ]
             }
    end
  end
end
