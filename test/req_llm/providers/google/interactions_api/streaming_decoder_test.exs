defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamingDecoderTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ResponseBuilder
  alias ReqLLM.StreamChunk

  @model_id "google:gemini-4-hydrogen"

  setup_all do
    assert {:ok, %LLMDB.Model{provider: :google, id: "gemini-4-hydrogen"} = model} =
             ReqLLM.model(@model_id)

    %{model: model}
  end

  defp decode_events(events, model, initial) do
    Enum.flat_map_reduce(events, initial, fn event, state ->
      Google.decode_stream_event(event, model, state)
    end)
  end

  defp start_step(index, step) do
    %{
      event: "step.start",
      data: %{"event_type" => "step.start", "index" => index, "step" => step}
    }
  end

  defp step_delta(index, delta) do
    %{
      event: "step.delta",
      data: %{"event_type" => "step.delta", "index" => index, "delta" => delta}
    }
  end

  defp stop_step(index) do
    %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => index}}
  end

  defp stop_step(index, step) do
    %{event: "step.stop", data: %{"event_type" => "step.stop", "index" => index, "step" => step}}
  end

  defp completed_interaction(id) do
    %{
      event: "interaction.completed",
      data: %{
        "event_type" => "interaction.completed",
        "interaction" => %{"id" => id, "status" => "completed"}
      }
    }
  end

  defp assert_tool_usage(chunks, first, cumulative) do
    assert [
             %StreamChunk{type: :content_part},
             %StreamChunk{type: :meta, metadata: %{usage: %{tool_usage: ^first}}},
             %StreamChunk{type: :content_part},
             %StreamChunk{type: :meta, metadata: %{usage: %{tool_usage: ^cumulative}}},
             %StreamChunk{
               type: :meta,
               metadata: %{
                 terminal?: true,
                 finish_reason: :stop,
                 usage: %{total_tokens: 60, tool_usage: ^cumulative}
               }
             }
           ] = chunks
  end

  defp build_media_response(chunks, model) do
    ResponseBuilder.build_response(chunks, List.last(chunks).metadata,
      context: Context.new([Context.user("Hi")]),
      model: model
    )
  end

  test "interaction detection checks event prefixes and structured SSE payloads", %{model: model} do
    stream = InteractionsAPI.Stream
    assert stream.stream_event?(%{"data" => %{"event_type" => "step.future"}})
    assert stream.stream_event?(%{data: ~s({"event_type":"interaction.future"})})
    refute stream.stream_event?(%{data: ~s({"event_type":invalid})})
    refute stream.stream_event?(nil)

    state = stream.init_stream_state(model)

    for event <- [
          %{"event" => "done"},
          %{data: "[DONE]"},
          %{"data" => "[DONE]"},
          %{data: nil},
          %{data: 42},
          %{event: "step.future", data: %{}}
        ] do
      assert {[], ^state} = stream.decode_stream_event(event, model, state)
      assert [] == stream.decode_stateless_stream_event(event, model)
    end
  end

  test "failed status updates keep the last usage and report the nested error", %{model: model} do
    stream = InteractionsAPI.Stream
    usage = %{"total_input_tokens" => 5}

    event = %{
      "event_type" => "interaction.status_update",
      "usage" => usage,
      "status" => "in_progress"
    }

    {_, state} = stream.decode_stream_event(event, model, nil)

    failed = %{
      "event_type" => "interaction.status_update",
      "status" => "failed",
      "interaction" => %{"status" => "in_progress", "error" => %{"message" => "invalid"}}
    }

    assert {[%StreamChunk{metadata: meta}], next} =
             stream.decode_stream_event(failed, model, state)

    assert meta.finish_reason_raw == "failed"
    assert %ResponseError{reason: "invalid"} = meta.error
    assert meta.usage.input_tokens == 5
    assert next.usage == state.usage
    refute next.terminated?
  end

  test "completion and flush do not repeat terminal chunks", %{model: model} do
    stream = InteractionsAPI.Stream
    event = completed_interaction("first")

    assert {[%StreamChunk{metadata: %{terminal?: true}}], state} =
             stream.decode_stream_event(event, model, [])

    assert {[], ^state} =
             stream.decode_stream_event(completed_interaction("second"), model, state)

    assert {[], ^state} = stream.flush_stream_state(model, state)
    assert {[], fresh} = stream.flush_stream_state(model, nil)
    assert fresh == stream.init_stream_state()
  end

  describe "stateful SSE decoding and flush" do
    test "decodes full multi-step Interactions stream from nil (2.5) and [] (4.0) states", %{
      model: model_4
    } do
      {:ok, model_25} = ReqLLM.model("google:gemini-2.5-flash")

      events = [
        %{
          id: "evt_1",
          event: "interaction.created",
          data: %{
            "event_type" => "interaction.created",
            "event_id" => "evt_1",
            "interaction" => %{
              "id" => "int_stream_1",
              "model" => "gemini-4-hydrogen",
              "status" => "in_progress"
            }
          }
        },
        %{
          id: "evt_2",
          event: "step.start",
          data: %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}}
        },
        %{
          id: "evt_3",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{
              "type" => "thought_summary",
              "content" => %{"type" => "text", "text" => "Planning "}
            }
          }
        },
        %{
          id: "evt_4",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 0,
            "delta" => %{"type" => "thought_signature", "signature" => "sig_t0"}
          }
        },
        %{id: "evt_5", event: "step.stop", data: %{"event_type" => "step.stop", "index" => 0}},
        %{
          id: "evt_6",
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 1,
            "step" => %{"type" => "google_search_call", "id" => "gs_s1"}
          }
        },
        %{
          id: "evt_7",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 1,
            "delta" => %{
              "type" => "google_search_call",
              "arguments" => %{"queries" => ["elixir"]}
            }
          }
        },
        %{id: "evt_8", event: "step.stop", data: %{"event_type" => "step.stop", "index" => 1}},
        %{
          id: "evt_9",
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 2,
            "step" => %{"type" => "model_output"}
          }
        },
        %{
          id: "evt_10",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 2,
            "delta" => %{"type" => "text", "text" => "Hello "}
          }
        },
        %{
          id: "evt_11",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 2,
            "delta" => %{
              "type" => "text_annotation",
              "annotations" => [%{"type" => "url_citation", "url" => "https://elixir-lang.org"}]
            }
          }
        },
        %{id: "evt_12", event: "step.stop", data: %{"event_type" => "step.stop", "index" => 2}},
        %{
          id: "evt_13",
          event: "step.start",
          data: %{
            "event_type" => "step.start",
            "index" => 3,
            "step" => %{"type" => "function_call", "id" => "fc_s1", "name" => "weather"}
          }
        },
        %{
          id: "evt_14",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 3,
            "delta" => %{"type" => "arguments_delta", "arguments" => ~s({"city":)}
          }
        },
        %{
          id: "evt_15",
          event: "step.delta",
          data: %{
            "event_type" => "step.delta",
            "index" => 3,
            "delta" => %{"type" => "arguments_delta", "arguments" => ~s("NYC"})}
          }
        },
        %{
          id: "evt_16",
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 3,
            "usage" => %{
              "total_input_tokens" => 12,
              "total_output_tokens" => 6,
              "total_thought_tokens" => 2,
              "total_tokens" => 20
            }
          }
        },
        %{
          id: "evt_17",
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{
              "id" => "int_stream_1",
              "status" => "requires_action",
              "usage" => %{
                "total_input_tokens" => 12,
                "total_output_tokens" => 6,
                "total_thought_tokens" => 2,
                "total_tokens" => 20
              }
            }
          }
        },
        %{data: "[DONE]"}
      ]

      for model <- [model_25, model_4] do
        {chunks, final_state} =
          decode_events(events, model, Google.init_stream_state(model))

        {flushed_chunks, flushed_state} = Google.flush_stream_state(model, final_state)
        assert flushed_chunks == []
        assert flushed_state.terminated? == true

        assert [
                 %StreamChunk{type: :meta},
                 %StreamChunk{type: :thinking, text: "Planning "},
                 %StreamChunk{type: :thinking, text: "", metadata: %{signature: "sig_t0"}},
                 %StreamChunk{
                   type: :content_part,
                   content_part: %ContentPart{type: :provider_block}
                 },
                 %StreamChunk{type: :meta},
                 %StreamChunk{type: :content, text: "Hello "},
                 %StreamChunk{type: :meta},
                 %StreamChunk{type: :meta},
                 %StreamChunk{type: :tool_call, name: "weather", arguments: %{"city" => "NYC"}},
                 %StreamChunk{type: :meta},
                 %StreamChunk{type: :meta, metadata: %{terminal?: true}} = meta_chunk
               ] = chunks

        assert meta_chunk.metadata[:finish_reason] == :tool_calls
        assert meta_chunk.metadata[:provider_meta]["last_event_id"] == "evt_17"
        assert meta_chunk.metadata[:usage].total_tokens == 20
        assert length(meta_chunk.metadata[:google_interactions_steps]) == 4
      end
    end

    test "emits terminal error metadata on error SSE event and flushes truncated streams", %{
      model: model
    } do
      init = Google.init_stream_state(model)

      events = [
        %{
          event: "interaction.created",
          data: %{"event_type" => "interaction.created", "interaction" => %{"id" => "int_err"}}
        },
        step_delta(0, %{"type" => "text", "text" => "Partial"})
      ]

      {chunks, partial} = decode_events(events, model, init)
      assert [%StreamChunk{type: :meta}, %StreamChunk{type: :content, text: "Partial"}] = chunks

      assert {[
                %StreamChunk{
                  type: :meta,
                  metadata: %{
                    finish_reason: :incomplete,
                    google_interactions_steps: [
                      %{
                        "type" => "model_output",
                        "content" => [%{"type" => "text", "text" => "Partial"}]
                      }
                    ]
                  }
                }
              ], _} = Google.flush_stream_state(model, partial)

      {err_chunks, err_state} =
        Google.decode_stream_event(
          %{
            event: "error",
            data: %{
              "event_type" => "error",
              "error" => %{"code" => "rate_limit", "message" => "Quota exceeded"}
            }
          },
          model,
          partial
        )

      assert err_state.terminated? == true

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata:
                   %{
                     terminal?: true,
                     finish_reason: :error,
                     error: %ResponseError{reason: "Quota exceeded"},
                     google_interactions_steps: [
                       %{
                         "type" => "model_output",
                         "content" => [%{"type" => "text", "text" => "Partial"}]
                       }
                     ]
                   } = err_meta
               }
             ] = err_chunks

      {:ok, errored_built} =
        ResponseBuilder.build_response(
          chunks ++ err_chunks,
          err_meta,
          context: Context.new([Context.user("Hi")]),
          model: model
        )

      assert errored_built.finish_reason == :error
      assert %ResponseError{reason: "Quota exceeded"} = errored_built.error
      assert ReqLLM.Response.text(errored_built) == "Partial"

      assert [%{"type" => "model_output"}] =
               InteractionsAPI.verified_interactions_steps(errored_built.message)
    end

    test "truncated function_call streams never emit empty-args ToolCalls or :tool_calls", %{
      model: model
    } do
      for partial_json <- [~s({"amount": 100, "to":), ~s({"amount": 100)] do
        trunc_events = [
          %{
            event: "interaction.created",
            data: %{
              "event_type" => "interaction.created",
              "interaction" => %{"id" => "int_trunc_fc", "status" => "in_progress"}
            }
          },
          start_step(0, %{"type" => "function_call", "id" => "fc_trunc", "name" => "transfer"}),
          step_delta(0, %{"type" => "arguments_delta", "arguments" => partial_json})
        ]

        {chunks, state} =
          decode_events(trunc_events, model, Google.init_stream_state(model))

        {flushed, _} = Google.flush_stream_state(model, state)
        all_chunks = chunks ++ flushed

        assert [%StreamChunk{type: :meta}] = chunks

        assert [
                 %StreamChunk{
                   type: :meta,
                   metadata: %{finish_reason: :incomplete, finish_reason_raw: "in_progress"}
                 } = meta
               ] = flushed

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

    test "incomplete terminal status after completed function_call keeps :incomplete", %{
      model: model
    } do
      failed_after_fc_events = [
        %{
          event: "interaction.created",
          data: %{
            "event_type" => "interaction.created",
            "interaction" => %{"id" => "int_fail_fc", "status" => "in_progress"}
          }
        },
        start_step(0, %{"type" => "function_call", "id" => "fc_ok", "name" => "lookup"}),
        step_delta(0, %{"type" => "arguments_delta", "arguments" => ~s({"q":"elixir"})}),
        stop_step(0),
        %{
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{"id" => "int_fail_fc", "status" => "incomplete"}
          }
        }
      ]

      {fc_chunks, _} =
        decode_events(failed_after_fc_events, model, Google.init_stream_state(model))

      assert [
               %StreamChunk{type: :meta},
               %StreamChunk{
                 type: :tool_call,
                 name: "lookup",
                 arguments: %{"q" => "elixir"},
                 metadata: %{id: "fc_ok"}
               },
               %StreamChunk{type: :meta, metadata: %{finish_reason: :incomplete, terminal?: true}}
             ] = fc_chunks
    end

    test "preserves wire step index order when step.stop events arrive out of order", %{
      model: model
    } do
      events = [
        start_step(0, %{"type" => "thought"}),
        start_step(1, %{"type" => "model_output"}),
        step_delta(0, %{"type" => "thought_signature", "signature" => "sig_0"}),
        step_delta(1, %{"type" => "text", "text" => "Answer"}),
        stop_step(1),
        stop_step(0),
        completed_interaction("int_ooo")
      ]

      {chunks, _} =
        decode_events(events, model, Google.init_stream_state(model))

      assert [
               %StreamChunk{type: :content, text: "Answer"},
               %StreamChunk{type: :thinking, text: "", metadata: %{signature: "sig_0"}},
               %StreamChunk{type: :meta, metadata: %{terminal?: true} = metadata}
             ] = chunks

      steps = metadata.google_interactions_steps
      assert Enum.map(steps, & &1["type"]) == ["thought", "model_output"]
    end

    test "ignores empty usage, preserves start payloads, interleaved blocks, and nil model", %{
      model: model
    } do
      events = [
        %{
          event: "interaction.created",
          data: %{
            "event_type" => "interaction.created",
            "interaction" => %{
              "id" => "int_edge",
              "agent" => "deep-research-pro",
              "status" => "in_progress"
            }
          }
        },
        start_step(0, %{
          "type" => "thought",
          "summary" => [%{"type" => "text", "text" => "Initial thought"}],
          "signature" => "sig_start"
        }),
        stop_step(0),
        start_step(1, %{
          "type" => "model_output",
          "content" => [%{"type" => "text", "text" => "Lead "}]
        }),
        step_delta(1, %{"type" => "text_annotation", "annotations" => [%{"id" => "a1"}]}),
        step_delta(1, %{
          "type" => "image",
          "data" => Base.encode64(<<1, 2, 3>>),
          "mime_type" => "image/png"
        }),
        step_delta(1, %{"type" => "text", "text" => "Tail"}),
        step_delta(1, %{
          "type" => "text",
          "text" => nil,
          "annotations" => [%{"id" => "a2"}]
        }),
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 1,
            "usage" => %{
              "total_input_tokens" => 10,
              "total_output_tokens" => 5,
              "total_tokens" => 15
            }
          }
        },
        start_step(2, %{"type" => "code_execution_result", "id" => "ce_1", "output" => "line1\n"}),
        step_delta(2, %{"type" => "code_execution_result", "id" => "ce_1", "output" => "line2"}),
        stop_step(2),
        %{
          event: "interaction.status_update",
          data: %{
            "event_type" => "interaction.status_update",
            "status" => "in_progress",
            "usage" => %{}
          }
        },
        %{
          event: "interaction.completed",
          data: %{
            "event_type" => "interaction.completed",
            "interaction" => %{
              "id" => "int_edge",
              "agent" => "deep-research-pro",
              "status" => "completed",
              "usage" => %{}
            }
          }
        }
      ]

      {chunks, _state} =
        Enum.flat_map_reduce(events, InteractionsAPI.init_stream_state(nil), fn event, state ->
          InteractionsAPI.decode_stream_event(event, nil, state)
        end)

      assert Enum.any?(
               chunks,
               &match?(%StreamChunk{type: :thinking, text: "Initial thought"}, &1)
             )

      assert Enum.any?(chunks, &match?(%StreamChunk{type: :content, text: "Lead "}, &1))
      assert Enum.any?(chunks, &match?(%StreamChunk{type: :content, text: "Tail"}, &1))

      meta_chunk = List.last(chunks)
      assert meta_chunk.metadata[:response_model] == "deep-research-pro"
      assert meta_chunk.metadata[:provider_meta]["agent"] == "deep-research-pro"
      assert meta_chunk.metadata[:usage].total_tokens == 15

      assert meta_chunk.metadata[:provider_meta]["google_usage"] == %{
               "total_input_tokens" => 10,
               "total_output_tokens" => 5,
               "total_tokens" => 15
             }

      [thought_step, model_output_step, ce_step] = meta_chunk.metadata[:google_interactions_steps]
      assert thought_step["signature"] == "sig_start"
      assert ce_step["id"] == "ce_1"
      assert ce_step["output"] == "line1\nline2"

      assert [
               %{"type" => "text", "text" => "Lead ", "annotations" => [%{"id" => "a1"}]},
               %{"type" => "image"},
               %{"type" => "text", "text" => "Tail", "annotations" => [%{"id" => "a2"}]}
             ] = model_output_step["content"]

      {:ok, built} =
        ResponseBuilder.build_response(
          chunks,
          meta_chunk.metadata,
          context: Context.new([Context.user("Go")]),
          model: model
        )

      assert ReqLLM.Response.annotations(built) == [%{"id" => "a1"}, %{"id" => "a2"}]
    end

    test "supports stateless 2-arity decode_stream_event/2 for signatures and tool calls", %{
      model: model
    } do
      sig_chunks =
        Google.decode_stream_event(
          step_delta(0, %{"type" => "thought_signature", "signature" => "sig_stateless"}),
          model
        )

      assert [%StreamChunk{type: :thinking, metadata: %{signature: "sig_stateless"}}] = sig_chunks

      stop_chunks =
        Google.decode_stream_event(
          stop_step(1, %{
            "type" => "function_call",
            "id" => "fc_stateless",
            "name" => "lookup",
            "arguments" => %{"q" => "hi"}
          }),
          model
        )

      assert [%StreamChunk{type: :tool_call, name: "lookup", arguments: %{"q" => "hi"}}] =
               stop_chunks
    end

    test "detects prefixed and unwrapped SSE events and initializes from [] state", %{
      model: model
    } do
      assert InteractionsAPI.stream_event?(%{event: "interaction.future_event", data: "{}"})

      assert InteractionsAPI.stream_event?(%{
               data: ~s({"event_type":"step.future_heartbeat"})
             })

      assert InteractionsAPI.stream_event?(%{"event_type" => "interaction.created"})

      {chunks_from_list, state_from_list} =
        Google.decode_stream_event(
          %{
            "event_type" => "interaction.created",
            "interaction" => %{"id" => "int_ls", "status" => "in_progress"}
          },
          model,
          []
        )

      assert [%StreamChunk{type: :meta, metadata: %{response_id: "int_ls"}}] = chunks_from_list
      assert state_from_list.status == "in_progress"
    end

    test "tracks interaction ID across stateful and stateless function steps", %{model: model} do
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

    test "a longer completion snapshot fills in missing steps without repeating streamed text" do
      model = ReqLLM.model!(@model_id)
      thought = %{"type" => "thought", "signature" => "sig"}
      reply = %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Hi"}]}
      stop = %{event: "step.stop", data: %{"index" => 1, "step" => reply}}

      {chunks, state} = Google.decode_stream_event(stop, model, Google.init_stream_state(model))
      assert [%StreamChunk{type: :content, text: "Hi"}] = chunks

      completed = %{
        event: "interaction.completed",
        data: %{"interaction" => %{"status" => "completed", "steps" => [thought, reply]}}
      }

      assert {[%StreamChunk{type: :meta, metadata: metadata}], _} =
               Google.decode_stream_event(completed, model, state)

      assert metadata.google_interactions_steps == [thought, reply]
    end

    test "slices completed snapshot steps to current turn after prior tool results", %{
      model: model
    } do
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

    test "decodes mid-step resume function_call and ignores unnamed partial calls", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      {[], s_delta} =
        Google.decode_stream_event(
          step_delta(0, %{"type" => "arguments_delta", "arguments" => ~s({"city":"SF"})}),
          model,
          init
        )

      {fc_chunks, s_fc_stop} =
        Google.decode_stream_event(
          stop_step(0, %{"type" => "function_call", "id" => "fc_resumed", "name" => "weather"}),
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
          stop_step(1),
          model,
          s_delta
          |> put_in([:steps, 1], %{"type" => "function_call", "_arg_chunks" => [~s({"a":1})]})
        )

      assert nil_fc_chunks == []
      refute Map.has_key?(s_nil_fc.completed_steps, 1)
    end

    test "decodes mid-step resume function_call with last_event_id and complete stop args", %{
      model: model
    } do
      init_resumed =
        Google.init_stream_state(model,
          google_api: :interactions,
          last_event_id: "evt_mid"
        )

      assert {[], mid_fc_1} =
               Google.decode_stream_event(
                 step_delta(0, %{"type" => "arguments_delta", "arguments" => ~s("NYC"})}),
                 model,
                 init_resumed
               )

      {fc_chunks, _} =
        Google.decode_stream_event(
          stop_step(0, %{
            "type" => "function_call",
            "id" => "fc_mid",
            "name" => "get_weather",
            "arguments" => %{"city" => "NYC"}
          }),
          model,
          mid_fc_1
        )

      assert [
               %StreamChunk{
                 type: :tool_call,
                 name: "get_weather",
                 arguments: %{"city" => "NYC"},
                 metadata: %{id: "fc_mid"}
               }
             ] =
               fc_chunks
    end

    test "replaces partial resumed model_output with full completed snapshot", %{model: model} do
      init_resumed =
        Google.init_stream_state(model,
          google_api: :interactions,
          last_event_id: "evt_mid"
        )

      {_, mid_text_1} =
        Google.decode_stream_event(
          start_step(0, %{"type" => "model_output"}),
          model,
          init_resumed
        )

      {_, mid_text_2} =
        Google.decode_stream_event(
          step_delta(0, %{"type" => "text", "text" => "partial."}),
          model,
          mid_text_1
        )

      {_, mid_text_3} =
        Google.decode_stream_event(
          stop_step(0),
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

    test "merges deltas when step.start arrives out of order after step.delta", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)

      events = [
        step_delta(2, %{"type" => "text", "text" => "World"}),
        start_step(2, %{
          "type" => "model_output",
          "content" => [%{"type" => "text", "text" => "Hello "}]
        }),
        stop_step(2)
      ]

      assert {[%StreamChunk{type: :content, text: "World"}], state} =
               decode_events(events, model, init)

      assert state.completed_steps[2] == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "Hello World"}]
             }
    end

    test "empty stop payloads retain the streamed thought and text", %{model: model} do
      initial = Google.init_stream_state(model, google_api: :interactions)
      thought = %{"type" => "thought", "summary" => []}
      output = %{"type" => "model_output", "content" => []}

      events = [
        start_step(0, thought),
        step_delta(0, %{"type" => "thought_summary", "text" => "Plan"}),
        stop_step(0, thought),
        start_step(1, output),
        step_delta(1, %{"type" => "text", "text" => "Answer"}),
        stop_step(1, Map.put(output, "_blocks_rev", []))
      ]

      assert {[
                %StreamChunk{type: :thinking, text: "Plan"},
                %StreamChunk{type: :content, text: "Answer"}
              ], state} =
               decode_events(events, model, initial)

      assert state.completed_steps[0]["summary"] == [%{"type" => "text", "text" => "Plan"}]
      assert state.completed_steps[1]["content"] == [%{"type" => "text", "text" => "Answer"}]
    end

    test "drops an incomplete call when the stop has no fallback arguments", %{model: model} do
      initial = Google.init_stream_state(model, google_api: :interactions)
      call = %{"type" => "function_call", "name" => "lookup"}

      events = [
        start_step(0, call),
        step_delta(0, %{"type" => "arguments_delta", "arguments" => "{"}),
        stop_step(0, call)
      ]

      assert {[], state} = decode_events(events, model, initial)
      assert state.completed_steps == %{}
      assert state.steps == %{}
    end

    test "coalesces consecutive thought_summary deltas and avoids stop duplication", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      start = start_step(0, %{"type" => "thought"})

      events = [
        start,
        step_delta(0, %{
          "type" => "thought_summary",
          "content" => %{"type" => "text", "text" => "Plan A "}
        }),
        step_delta(0, %{
          "type" => "thought_summary",
          "content" => %{"type" => "text", "text" => "Plan B"}
        }),
        stop_step(0)
      ]

      assert {[
                %StreamChunk{type: :thinking, text: "Plan A "},
                %StreamChunk{type: :thinking, text: "Plan B"}
              ], combined} =
               decode_events(events, model, init)

      assert combined.completed_steps[0]["summary"] == [
               %{"type" => "text", "text" => "Plan A Plan B"}
             ]

      assert {[], started} = Google.decode_stream_event(start, model, init)
      echoed = %{"type" => "text", "text" => "Echoed"}

      events = [
        step_delta(0, %{"type" => "thought_summary", "content" => echoed}),
        stop_step(0, %{"type" => "thought", "summary" => [echoed]})
      ]

      assert {[%StreamChunk{type: :thinking, text: "Echoed"}], finished} =
               decode_events(events, model, started)

      assert finished.completed_steps[0]["summary"] == [%{"type" => "text", "text" => "Echoed"}]
    end

    test "sets failed terminal error metadata and preserves raw in_progress on flush", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      {failed_done_chunks, _} =
        Google.decode_stream_event(
          %{
            event: "interaction.completed",
            data: %{
              "event_type" => "interaction.completed",
              "interaction" => %{
                "id" => "int_fail_done",
                "status" => "failed",
                "errors" => [%{"code" => "internal", "message" => "Agent failed"}]
              }
            }
          },
          model,
          init
        )

      failed_meta = List.last(failed_done_chunks).metadata
      assert failed_meta[:finish_reason] == :error
      assert %ResponseError{reason: "Agent failed"} = failed_meta[:error]

      assert failed_meta[:provider_meta]["errors"] == [
               %{"code" => "internal", "message" => "Agent failed"}
             ]

      {_, s_status} =
        Google.decode_stream_event(
          %{
            event: "interaction.status_update",
            data: %{
              "event_type" => "interaction.status_update",
              "interaction_id" => "int_trunc",
              "status" => "in_progress"
            }
          },
          model,
          init
        )

      {flushed_trunc, _} = Google.flush_stream_state(model, s_status)
      assert List.last(flushed_trunc).metadata[:finish_reason_raw] == "in_progress"
    end

    test "preserves step.stop-carried thought summary, signature, and model_output content", %{
      model: model
    } do
      init = Google.init_stream_state(model)

      {[], s1} =
        Google.decode_stream_event(
          start_step(0, %{"type" => "thought"}),
          model,
          init
        )

      {t_stop_chunks, s2} =
        Google.decode_stream_event(
          stop_step(0, %{
            "type" => "thought",
            "summary" => [%{"type" => "text", "text" => "Stop-only thought"}],
            "signature" => "sig_stop_thought"
          }),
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
          start_step(1, %{"type" => "model_output"}),
          model,
          s2
        )

      {m_stop_chunks, s4} =
        Google.decode_stream_event(
          stop_step(1, %{
            "type" => "model_output",
            "content" => [
              %{
                "type" => "text",
                "text" => "Stop-only answer",
                "annotations" => [%{"id" => "ann_stop"}]
              }
            ]
          }),
          model,
          s3
        )

      assert [
               %StreamChunk{
                 type: :content_part,
                 content_part: %ContentPart{type: :text, text: "Stop-only answer"}
               }
             ] = m_stop_chunks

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

    test "skips JSON object decoding on incomplete or flushed schema-only streams", %{
      model: model
    } do
      schema_state =
        Google.init_stream_state(model,
          google_api: :interactions,
          response_format: %{
            "type" => "object",
            "properties" => %{"ok" => %{"type" => "boolean"}}
          }
        )

      assert schema_state.expect_json_object? == true

      {_, partial_obj_state} =
        Google.decode_stream_event(
          start_step(0, %{"type" => "model_output"}),
          model,
          schema_state
        )

      {_, partial_obj_state} =
        Google.decode_stream_event(
          step_delta(0, %{"type" => "text", "text" => ~s({"ok":)}),
          model,
          partial_obj_state
        )

      {_, partial_obj_state} =
        Google.decode_stream_event(
          stop_step(0),
          model,
          partial_obj_state
        )

      {budget_chunks, _} =
        Google.decode_stream_event(
          %{
            event: "interaction.completed",
            data: %{
              "event_type" => "interaction.completed",
              "interaction" => %{"id" => "int_trunc_obj", "status" => "budget_exceeded"}
            }
          },
          model,
          partial_obj_state
        )

      refute Map.has_key?(List.last(budget_chunks).metadata, :object)

      {flush_chunks, _} = Google.flush_stream_state(model, partial_obj_state)
      refute Map.has_key?(List.last(flush_chunks).metadata, :object)
    end

    test "tracks multi-step built-in tool usage across step.stop and flush_stream_state", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, s1} =
        Google.decode_stream_event(
          %{
            "event" => "step.stop",
            "data" =>
              Jason.encode!(%{
                "event_type" => "step.stop",
                "index" => 0,
                "step" => %{
                  "type" => "google_search_call",
                  "id" => "gs_1",
                  "arguments" => %{"queries" => ["elixir"]}
                }
              })
          },
          model,
          init
        )

      {_, s2} =
        Google.decode_stream_event(
          start_step(1, %{
            "type" => "code_execution_call",
            "id" => "ce_1",
            "language" => "PYTHON",
            "code" => "x = "
          }),
          model,
          s1
        )

      {_, s3} =
        Google.decode_stream_event(
          step_delta(1, %{
            "event_type" => "step.delta",
            "type" => "code_execution_call",
            "language" => "PYTHON",
            "code" => "1"
          }),
          model,
          s2
        )

      {_, s4} =
        Google.decode_stream_event(
          stop_step(2, %{
            "type" => "google_search_call",
            "id" => "gs_2",
            "arguments" => %{"queries" => ["phoenix", "otp"]}
          }),
          model,
          s3
        )

      {flushed, _} = Google.flush_stream_state(model, s4)
      flushed_meta = List.last(flushed).metadata

      assert flushed_meta[:usage].tool_usage == %{
               web_search: %{count: 3, unit: :query},
               code_execution: %{count: 1, unit: :call}
             }

      assert length(flushed_meta[:provider_meta]["builtin_tools"]) == 3

      ce_step = Enum.find(flushed_meta[:google_interactions_steps], &(&1["id"] == "ce_1"))
      assert ce_step["language"] == "PYTHON"
      assert ce_step["code"] == "x = 1"
      refute Map.has_key?(ce_step, "event_type")
    end

    test "ignores ping and [DONE] events and decodes binary error SSE wrappers", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)

      assert {[], ^init} = Google.decode_stream_event(%{event: "ping", data: nil}, model, init)
      assert {[], ^init} = Google.decode_stream_event(%{"data" => "[DONE]"}, model, init)

      {err_chunks, _} =
        Google.decode_stream_event(
          %{"event" => "error", "data" => "Upstream proxy unavailable"},
          model,
          init
        )

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{
                   terminal?: true,
                   finish_reason: :error,
                   error: %ResponseError{reason: "Upstream proxy unavailable"}
                 }
               }
             ] = err_chunks
    end

    test "handles SSE error events with non-map error fields without crashing", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)

      for {payload, reason} <- [
            {%{"error" => "upstream timeout"}, "upstream timeout"},
            {%{"error" => ["unexpected", "list"]}, "Google Interactions stream error"},
            {%{"errors" => [%{"code" => "internal", "message" => "Agent failed"}]},
             "Agent failed"}
          ] do
        data = Map.put(payload, "event_type", "error")
        event = %{event: "error", data: data}

        assert {[%StreamChunk{type: :meta, metadata: meta}], %{terminated?: true}} =
                 Google.decode_stream_event(event, model, init)

        assert %{
                 terminal?: true,
                 finish_reason: :error,
                 error: %ResponseError{reason: ^reason, response_body: ^data}
               } = meta

        if Map.has_key?(payload, "errors") do
          assert meta.provider_meta["errors"] == [
                   %{"code" => "internal", "message" => "Agent failed"}
                 ]
        end
      end
    end

    test "uses final arguments if the last fragment is incomplete", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)
      args = %{"q" => "ok"}
      call = %{"type" => "function_call", "name" => "lookup", "signature" => "sig"}

      events = [
        start_step(3, call),
        step_delta(3, %{"type" => "arguments_delta", "arguments" => "{"}),
        stop_step(3, Map.put(call, "arguments", args))
      ]

      assert {[
                %StreamChunk{
                  type: :tool_call,
                  arguments: ^args,
                  metadata: %{id: "call_3", signature: "sig"}
                }
              ], state} =
               decode_events(events, model, init)

      assert state.completed_steps[3] == Map.merge(call, %{"arguments" => args, "id" => "call_3"})
    end

    test "attaches flat thought_summary and stream signatures to steps", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)

      created = %{
        event: "interaction.created",
        data: %{
          "event_type" => "interaction.created",
          "interaction" => %{"id" => "int_sig", "status" => "in_progress"}
        }
      }

      assert {[%StreamChunk{type: :meta}], state} =
               Google.decode_stream_event(created, model, init)

      assert {[], state} =
               Google.decode_stream_event(start_step(0, %{"type" => "thought"}), model, state)

      summary = step_delta(0, %{"type" => "thought_summary", "text" => "Flat thinking"})

      assert {[%StreamChunk{type: :thinking, text: "Flat thinking"}], state} =
               Google.decode_stream_event(summary, model, state)

      assert {[], state} =
               decode_events(
                 [
                   stop_step(0),
                   start_step(1, %{"type" => "function_call", "name" => "lookup"}),
                   step_delta(1, %{"type" => "thought_signature", "signature" => "sig_fc_stream"})
                 ],
                 model,
                 state
               )

      refute Map.has_key?(state.completed_steps[0], "signature")

      call =
        stop_step(1, %{
          "type" => "function_call",
          "name" => "lookup",
          "arguments" => %{"q" => "ok"}
        })

      assert {[
                %StreamChunk{
                  type: :tool_call,
                  name: "lookup",
                  arguments: %{"q" => "ok"},
                  metadata: %{id: "call_int_sig_1", signature: "sig_fc_stream"}
                }
              ], state} = Google.decode_stream_event(call, model, state)

      assert state.completed_steps[1]["id"] == "call_int_sig_1"
      assert state.completed_steps[1]["signature"] == "sig_fc_stream"

      output = start_step(2, %{"type" => "model_output"})
      assert {[], state} = Google.decode_stream_event(output, model, state)
      text = step_delta(2, %{"type" => "text", "text" => "Done"})

      assert {[%StreamChunk{type: :content, text: "Done"}], state} =
               Google.decode_stream_event(text, model, state)

      signature = step_delta(2, %{"type" => "thought_signature", "signature" => "sig_mo_stream"})
      assert {[], state} = decode_events([signature, stop_step(2)], model, state)
      assert state.completed_steps[2]["signature"] == "sig_mo_stream"
      assert state.completed_steps[1]["signature"] == "sig_fc_stream"

      completed = %{
        event: "interaction.completed",
        data: %{"event_type" => "interaction.completed", "interaction" => %{"id" => "int_sig"}}
      }

      assert {[
                %StreamChunk{
                  type: :meta,
                  metadata: %{
                    terminal?: true,
                    finish_reason: :tool_calls,
                    finish_reason_raw: "completed"
                  }
                }
              ], finished} =
               Google.decode_stream_event(completed, model, state)

      duplicate = %{
        event: "interaction.status_update",
        data: %{"event_type" => "interaction.status_update", "status" => "completed"}
      }

      assert {[], ^finished} = Google.decode_stream_event(duplicate, model, finished)
    end

    test "maps flushed truncated status to :incomplete and status_update cancelled", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, trunc_state} =
        Google.decode_stream_event(
          %{
            event: "interaction.created",
            data: %{
              "event_type" => "interaction.created",
              "interaction" => %{"id" => "int_cut", "status" => "in_progress"}
            }
          },
          model,
          init
        )

      {flushed, _} = Google.flush_stream_state(model, trunc_state)

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{finish_reason: :incomplete, finish_reason_raw: "in_progress"}
               }
             ] = flushed

      {status_chunks, _} =
        Google.decode_stream_event(
          %{
            event: "interaction.status_update",
            data: %{
              "event_type" => "interaction.status_update",
              "interaction" => %{"id" => "int_nested", "status" => "cancelled"}
            }
          },
          model,
          init
        )

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{response_id: "int_nested", finish_reason: :cancelled}
               }
             ] = status_chunks
    end

    test "preserves accumulated usage and tool_usage across interaction.status_update events", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      {_, after_stop} =
        Google.decode_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => %{
                "type" => "google_search_call",
                "id" => "gs_1",
                "arguments" => %{"queries" => ["elixir"]}
              },
              "usage" => %{
                "total_input_tokens" => 120,
                "total_output_tokens" => 30
              }
            }
          },
          model,
          init
        )

      {status_no_usage_chunks, after_status_no_usage} =
        Google.decode_stream_event(
          %{
            event: "interaction.status_update",
            data: %{
              "event_type" => "interaction.status_update",
              "interaction_id" => "int_su",
              "status" => "in_progress",
              "continuation_token" => "ct_1"
            }
          },
          model,
          after_stop
        )

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{
                   response_id: "int_su",
                   usage: %{
                     input_tokens: 120,
                     output_tokens: 30,
                     total_tokens: 150,
                     tool_usage: %{web_search: %{count: 1, unit: :query}}
                   }
                 }
               }
             ] = status_no_usage_chunks

      {status_empty_usage_chunks, after_status_empty_usage} =
        Google.decode_stream_event(
          %{
            event: "interaction.status_update",
            data: %{
              "event_type" => "interaction.status_update",
              "interaction_id" => "int_su",
              "status" => "in_progress",
              "usage" => %{}
            }
          },
          model,
          after_status_no_usage
        )

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{
                   usage: %{
                     input_tokens: 120,
                     output_tokens: 30,
                     total_tokens: 150,
                     tool_usage: %{web_search: %{count: 1, unit: :query}}
                   }
                 }
               }
             ] = status_empty_usage_chunks

      assert after_status_empty_usage.usage == %{
               input_tokens: 120,
               output_tokens: 30,
               total_tokens: 150,
               cached_tokens: 0,
               reasoning_tokens: 0,
               tool_use_input_tokens: 0,
               tool_usage: %{web_search: %{count: 1, unit: :query}}
             }
    end

    test "replaces empty step.start text with model_output stop content and annotations", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      empty_start_events = [
        start_step(0, %{
          "type" => "model_output",
          "content" => [%{"type" => "text", "text" => ""}]
        }),
        stop_step(0, %{
          "type" => "model_output",
          "content" => [
            %{
              "type" => "text",
              "text" => "Stop text",
              "annotations" => [%{"id" => "ann_empty_start"}]
            }
          ]
        })
      ]

      {empty_start_chunks, empty_start_state} =
        decode_events(empty_start_events, model, init)

      assert [
               %StreamChunk{
                 type: :content_part,
                 content_part: %ContentPart{type: :text, text: "Stop text"}
               }
             ] = empty_start_chunks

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

    test "a shorter or reordered stop list appends only new annotations", %{model: model} do
      [a, b, c] = Enum.map(["a", "b", "c"], &%{"id" => &1})
      init = Google.init_stream_state(model, google_api: :interactions)
      start = start_step(0, %{"type" => "model_output"})
      delta = step_delta(0, %{"type" => "text", "text" => "Hello", "annotations" => [a, b]})
      {_, state} = decode_events([start, delta], model, init)

      for {incoming, expected, extra} <- [{[a], [a, b], []}, {[b, c, a], [a, b, c], [[a, b, c]]}] do
        content = [%{"type" => "text", "annotations" => incoming}]
        stop = stop_step(0, %{"type" => "model_output", "content" => content})
        {chunks, final} = Google.decode_stream_event(stop, model, state)
        assert Enum.map(chunks, & &1.metadata.annotations) == extra

        assert [%{"text" => "Hello", "annotations" => ^expected}] =
                 final.completed_steps[0]["content"]
      end
    end

    test "a thought without text still emits the summary from the stop event", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)
      summary = [%{"type" => "text", "text" => "New"}]

      events = [
        start_step(0, %{"type" => "thought", "summary" => [%{"type" => "image"}]}),
        stop_step(0, %{"type" => "thought", "summary" => summary})
      ]

      assert {[%StreamChunk{type: :thinking, text: "New"}], final} =
               decode_events(events, model, init)

      assert final.completed_steps[0]["summary"] == summary
    end

    test "a stop event emits only new text and keeps the final provider content", %{model: model} do
      for {deltas, final, expected} <- [
            {["ha", "ha"], "haha", ["ha", "ha"]},
            {["Hel", "lo"], "Hello!", ["Hel", "lo", "!"]},
            {["A"], "A💡", ["A", "💡"]},
            {["Hey"], "Hello", ["Hey"]},
            {[], "Hello", ["Hello"]}
          ] do
        start = start_step(0, %{"type" => "model_output"})
        events = Enum.map(deltas, &step_delta(0, %{"type" => "text", "text" => &1}))
        content = [%{"type" => "text", "text" => final}]
        stop = stop_step(0, %{"type" => "model_output", "content" => content})
        init = Google.init_stream_state(model, google_api: :interactions)

        {chunks, state} =
          decode_events(
            [start | events] ++ [stop, completed_interaction("int_text")],
            model,
            init
          )

        assert Enum.map(chunks, & &1.type) ==
                 List.duplicate(:content, length(expected)) ++ [:meta]

        assert for(%StreamChunk{type: :content, text: text} <- chunks, do: text) == expected
        assert List.last(chunks).metadata.terminal?
        assert state.completed_steps[0]["content"] == content
      end
    end

    test "merges streamed text deltas with model_output stop annotations and media", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      delta_plus_stop_events = [
        start_step(0, %{"type" => "model_output"}),
        step_delta(0, %{"type" => "text", "text" => "Streamed "}),
        step_delta(0, %{"type" => "text", "text" => "answer"}),
        stop_step(0, %{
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
        }),
        completed_interaction("int_mo_stop")
      ]

      {mo_chunks, mo_state} =
        decode_events(delta_plus_stop_events, model, init)

      assert [
               %StreamChunk{type: :content, text: "Streamed "},
               %StreamChunk{type: :content, text: "answer"},
               %StreamChunk{type: :meta},
               %StreamChunk{
                 type: :content_part,
                 content_part: %ContentPart{
                   type: :image_url,
                   url: "https://example.com/chart.png"
                 }
               },
               %StreamChunk{type: :meta, metadata: %{terminal?: true}}
             ] = mo_chunks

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
        build_media_response(mo_chunks, model)

      assert ReqLLM.Response.text(mo_built) == "Streamed answer"
      assert ReqLLM.Response.annotations(mo_built) == [%{"id" => "ann_stop"}]

      assert [
               %ContentPart{type: :text, text: "Streamed answer"},
               %ContentPart{type: :image_url, url: "https://example.com/chart.png"}
             ] = mo_built.message.content
    end

    test "prefers step.stop type over earlier thought_signature delta on call and output", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      sig_first_fc_events = [
        step_delta(0, %{"type" => "thought_signature", "signature" => "sig_fc"}),
        stop_step(0, %{
          "type" => "function_call",
          "id" => "fc_no_start",
          "name" => "lookup",
          "arguments" => %{"q" => "elixir"}
        })
      ]

      {fc_chunks, fc_state} =
        decode_events(sig_first_fc_events, model, init)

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
        step_delta(0, %{"type" => "thought_signature", "signature" => "sig_mo"}),
        stop_step(0, %{
          "type" => "model_output",
          "content" => [%{"type" => "text", "text" => "After sig"}]
        })
      ]

      {sig_mo_chunks, sig_mo_state} =
        decode_events(sig_first_mo_events, model, init)

      assert [%StreamChunk{type: :content, text: "After sig"}] = sig_mo_chunks

      assert sig_mo_state.completed_steps[0] == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "After sig"}],
               "signature" => "sig_mo"
             }
    end

    test "recovers thought summary from step.stop after empty delta or empty start", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      empty_thought_delta_events = [
        start_step(0, %{"type" => "thought"}),
        step_delta(0, %{"type" => "thought_summary", "text" => ""}),
        stop_step(0, %{
          "type" => "thought",
          "summary" => [%{"type" => "text", "text" => "Stop summary after empty delta"}]
        })
      ]

      {etd_chunks, recovered} =
        decode_events(empty_thought_delta_events, model, init)

      assert [%StreamChunk{type: :thinking, text: "Stop summary after empty delta"}] = etd_chunks

      assert recovered.completed_steps[0]["summary"] == [
               %{"type" => "text", "text" => "Stop summary after empty delta"}
             ]

      empty_thought_start_events = [
        start_step(0, %{
          "type" => "thought",
          "summary" => [%{"type" => "text", "text" => ""}]
        }),
        stop_step(0, %{
          "type" => "thought",
          "summary" => [%{"type" => "text", "text" => "Stop summary after empty start"}]
        })
      ]

      {ets_chunks, recovered} =
        decode_events(empty_thought_start_events, model, init)

      assert [%StreamChunk{type: :thinking, text: "Stop summary after empty start"}] = ets_chunks

      assert recovered.completed_steps[0]["summary"] == [
               %{"type" => "text", "text" => "Stop summary after empty start"}
             ]
    end

    test "preserves grounding tool_usage when later step usage omits grounding metadata", %{
      model: model
    } do
      init = Google.init_stream_state(model, google_api: :interactions)

      grounding_stream_events = [
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "google_search_call",
              "id" => "gs_1",
              "arguments" => %{"queries" => ["elixir"]}
            },
            "usage" => %{
              "total_input_tokens" => 50,
              "total_output_tokens" => 10,
              "grounding_tool_count" => [%{"tool" => "google_search", "count" => 3}]
            }
          }
        },
        stop_step(1, %{"type" => "code_execution_call", "id" => "ce_1"}),
        completed_interaction("int_grounding_keep")
      ]

      {g_chunks, _} =
        decode_events(grounding_stream_events, model, init)

      assert_tool_usage(g_chunks, %{web_search: %{count: 3, unit: :query}}, %{
        web_search: %{count: 3, unit: :query},
        code_execution: %{count: 1, unit: :call}
      })

      multi_search_stream_events = [
        %{
          event: "step.stop",
          data: %{
            "event_type" => "step.stop",
            "index" => 0,
            "step" => %{
              "type" => "google_search_call",
              "id" => "gs_1",
              "arguments" => %{"queries" => ["q1"]}
            },
            "usage" => %{
              "total_input_tokens" => 50,
              "total_output_tokens" => 10
            }
          }
        },
        stop_step(1, %{
          "type" => "google_search_call",
          "id" => "gs_2",
          "arguments" => %{"queries" => ["q2"]}
        }),
        completed_interaction("int_multi_search")
      ]

      {ms_chunks, _} =
        decode_events(multi_search_stream_events, model, init)

      assert_tool_usage(ms_chunks, %{web_search: %{count: 1, unit: :query}}, %{
        web_search: %{count: 2, unit: :query}
      })
    end

    test "deduplicates delta media and preserves step.stop-only text annotations", %{model: model} do
      init = Google.init_stream_state(model, google_api: :interactions)

      image = %{
        "type" => "image",
        "data" => Base.encode64(<<4, 5, 6>>),
        "mime_type" => "image/png"
      }

      dedup_stop_events = [
        start_step(0, %{"type" => "model_output"}),
        step_delta(0, %{"type" => "text", "text" => "Lead", "annotations" => [%{"id" => "a1"}]}),
        step_delta(0, image),
        stop_step(0, %{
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
        }),
        completed_interaction("int_dedup_stop")
      ]

      {dedup_chunks, _} =
        decode_events(dedup_stop_events, model, init)

      assert [
               %StreamChunk{type: :content, text: "Lead"},
               %StreamChunk{type: :meta},
               %StreamChunk{
                 type: :content_part,
                 content_part: %ContentPart{
                   type: :image,
                   data: <<4, 5, 6>>,
                   media_type: "image/png"
                 }
               },
               %StreamChunk{type: :meta},
               %StreamChunk{type: :meta, metadata: %{terminal?: true, finish_reason: :stop}}
             ] = dedup_chunks

      {:ok, dedup_built} =
        build_media_response(dedup_chunks, model)

      assert ReqLLM.Response.annotations(dedup_built) == [%{"id" => "a1"}, %{"id" => "a2"}]

      ann_only_stop_events = [
        start_step(0, %{"type" => "model_output"}),
        step_delta(0, %{"type" => "text", "text" => "Streamed"}),
        stop_step(0, %{
          "type" => "model_output",
          "content" => [
            %{"type" => "text", "text" => "", "annotations" => [%{"id" => "ann_only"}]}
          ]
        })
      ]

      {ann_only_chunks, ann_only_state} =
        decode_events(ann_only_stop_events, model, init)

      assert ann_only_state.rev_annotations == [%{"id" => "ann_only"}]

      assert [
               %StreamChunk{type: :content, text: "Streamed"},
               %StreamChunk{type: :meta, metadata: %{annotations: [%{"id" => "ann_only"}]}}
             ] = ann_only_chunks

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

  test "media deltas without a start event are emitted once even if the final step repeats the data",
       %{model: model} do
    state = InteractionsAPI.Stream.init_stream_state(model)

    assert {[], ^state} =
             InteractionsAPI.Stream.decode_stream_event(%{event: "done"}, model, state)

    for {type, mime} <- [
          {"audio", "audio/mpeg"},
          {"video", "video/mp4"},
          {"document", "application/pdf"}
        ] do
      part = %{"type" => type, "data" => Base.encode64("demo")}

      events = [
        step_delta(0, part),
        stop_step(0, %{"type" => "model_output", "content" => [part]}),
        completed_interaction("media")
      ]

      {chunks, _} = decode_events(events, model, state)

      assert [%{content_part: %{type: :file, data: "demo", media_type: ^mime}}] =
               Enum.filter(chunks, &(&1.type == :content_part))

      assert List.last(chunks).metadata.terminal?
    end
  end
end
