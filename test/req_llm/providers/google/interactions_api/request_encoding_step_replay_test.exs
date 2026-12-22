defmodule ReqLLM.Providers.Google.InteractionsAPI.RequestEncodingStepReplayTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.ToolCall

  @model_id "google:gemini-4-hydrogen"

  describe "stateless StepList replay and thought signature preservation" do
    test "encodes verbatim replay, reconstructed fallback, error results, and provider block filtering" do
      recorded_steps = [
        %{"type" => "thought", "signature" => "sig_recorded"},
        %{
          "type" => "google_search_call",
          "id" => "gs_1",
          "arguments" => %{"queries" => ["elixir"]}
        },
        %{
          "type" => "function_call",
          "id" => "call_1",
          "name" => "calc",
          "arguments" => %{"x" => 2}
        }
      ]

      verbatim_assistant = %Message{
        role: :assistant,
        content: [ContentPart.text("Let me calculate")],
        tool_calls: [ToolCall.new("call_1", "calc", ~s({"x":2}))]
      }

      verbatim_resp =
        InteractionsAPI.preserve_interactions_steps(
          %ReqLLM.Response{
            id: "int_1",
            model: "gemini-4-hydrogen",
            context: Context.new([]),
            message: verbatim_assistant
          },
          recorded_steps
        )

      reconstructed_assistant = %Message{
        role: :assistant,
        reasoning_details: [
          %Message.ReasoningDetails{
            text: "Checking both tools",
            signature: "sig_recon",
            encrypted?: true,
            provider: :google,
            format: "google-interactions-v1",
            index: 0
          }
        ],
        content: [
          ContentPart.provider_block(:google, %{"type" => "code_execution_call", "id" => "ce_1"}),
          ContentPart.provider_block(:anthropic, %{"type" => "thinking", "thinking" => "foreign"}),
          ContentPart.text("Calling search", %{
            annotations: [%{"type" => "url_citation", "url" => "https://example.com"}]
          })
        ],
        tool_calls: [ToolCall.new("call_2", "fetch_doc", ~s({"id":"doc_9"}))]
      }

      error_tool_msg = %Message{
        role: :tool,
        tool_call_id: "call_2",
        content: [ContentPart.text("timeout reached")],
        metadata: %{is_error: true}
      }

      context =
        Context.new([
          Context.user("Start"),
          verbatim_resp.message,
          Context.tool_result_message("calc", "call_1", %{value: 4}),
          reconstructed_assistant,
          error_tool_msg,
          Context.user("Summarize")
        ])

      body = InteractionsAPI.build_request_body(@model_id, context, google_api: :interactions)

      assert body["input"] == [
               %{"type" => "user_input", "content" => [%{"type" => "text", "text" => "Start"}]},
               %{"type" => "thought", "signature" => "sig_recorded"},
               %{
                 "type" => "google_search_call",
                 "id" => "gs_1",
                 "arguments" => %{"queries" => ["elixir"]}
               },
               %{
                 "type" => "function_call",
                 "id" => "call_1",
                 "name" => "calc",
                 "arguments" => %{"x" => 2}
               },
               %{
                 "type" => "function_result",
                 "call_id" => "call_1",
                 "name" => "calc",
                 "result" => [%{"type" => "text", "text" => ~s({"value":4})}]
               },
               %{
                 "type" => "thought",
                 "signature" => "sig_recon",
                 "summary" => [%{"type" => "text", "text" => "Checking both tools"}]
               },
               %{"type" => "code_execution_call", "id" => "ce_1"},
               %{
                 "type" => "model_output",
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => "Calling search",
                     "annotations" => [
                       %{"type" => "url_citation", "url" => "https://example.com"}
                     ]
                   }
                 ]
               },
               %{
                 "type" => "function_call",
                 "id" => "call_2",
                 "name" => "fetch_doc",
                 "arguments" => %{"id" => "doc_9"}
               },
               %{
                 "type" => "function_result",
                 "call_id" => "call_2",
                 "name" => "fetch_doc",
                 "result" => [%{"type" => "text", "text" => "timeout reached"}],
                 "is_error" => true
               },
               %{
                 "type" => "user_input",
                 "content" => [%{"type" => "text", "text" => "Summarize"}]
               }
             ]
    end

    test "resolves newest tool names on colliding call_ids across turns" do
      collision_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("Turn 1"),
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [ToolCall.new("call_0", "old_tool", ~s({"v":1}))]
            },
            Context.tool_result_message("old_tool", "call_0", "old_res"),
            Context.user("Turn 2"),
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [ToolCall.new("call_0", "new_tool", ~s({"v":2}))]
            },
            %Message{
              role: :tool,
              tool_call_id: "call_0",
              content: [],
              metadata: %{tool_output: {:ok, :done}}
            }
          ]),
          google_api: :interactions
        )

      latest_result = List.last(collision_body["input"])
      assert latest_result["type"] == "function_result"
      assert latest_result["name"] == "new_tool"
      assert latest_result["result"] == "{:ok, :done}"
    end

    test "reconstructs partial and string-keyed thoughts cleanly" do
      replay_msg = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "", metadata: %{}},
          ContentPart.text("Before"),
          %ContentPart{
            type: :provider_block,
            data: %{"type" => "google_search_call", "arguments" => %{"queries" => ["elixir"]}},
            metadata: %{"provider" => "google"}
          },
          ContentPart.text("After"),
          %ContentPart{type: :thinking, text: nil, metadata: %{}}
        ],
        reasoning_details: [
          %{text: "Partial atom thought"},
          %{"text" => "String thought", "signature" => "sig_str"},
          %{text: "", signature: nil}
        ]
      }

      replay_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("First"),
            replay_msg,
            %Message{role: :tool, tool_call_id: "c1", name: "fn1", content: []}
          ]),
          google_api: :interactions
        )

      [user_step, thought1, out1, search_step, out2, thought2, tool_res] = replay_body["input"]
      assert user_step["type"] == "user_input"

      assert thought1 == %{
               "type" => "thought",
               "summary" => [%{"type" => "text", "text" => "Partial atom thought"}]
             }

      assert out1 == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "Before"}]
             }

      assert search_step["type"] == "google_search_call"

      assert out2 == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => "After"}]
             }

      assert thought2 == %{
               "type" => "thought",
               "signature" => "sig_str",
               "summary" => [%{"type" => "text", "text" => "String thought"}]
             }

      assert tool_res["result"] == ""
    end

    test "reconstruct_assistant_steps preserves order for mixed signature-only and summarized thoughts" do
      {:ok, model} = ReqLLM.model(@model_id)

      {:ok, resp1} =
        InteractionsAPI.decode_interaction_body(
          %{
            "id" => "int_mix_1",
            "status" => "requires_action",
            "steps" => [
              %{"type" => "thought", "signature" => "sig_0"},
              %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Lead"}]},
              %{
                "type" => "thought",
                "signature" => "sig_2",
                "summary" => [%{"type" => "text", "text" => "Checking tool"}]
              },
              %{"type" => "function_call", "id" => "fc_1", "name" => "lookup", "arguments" => %{}}
            ]
          },
          model,
          Context.new([Context.user("Go")])
        )

      body1 =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("Go"),
            %{resp1.message | metadata: %{}},
            Context.tool_result("fc_1", "lookup", "ok")
          ]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{"type" => "thought", "signature" => "sig_0"},
               %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Lead"}]},
               %{
                 "type" => "thought",
                 "signature" => "sig_2",
                 "summary" => [%{"type" => "text", "text" => "Checking tool"}]
               },
               %{"type" => "function_call", "id" => "fc_1"},
               %{"type" => "function_result", "call_id" => "fc_1"}
             ] = body1["input"]

      {:ok, resp2} =
        InteractionsAPI.decode_interaction_body(
          %{
            "id" => "int_mix_2",
            "status" => "requires_action",
            "steps" => [
              %{
                "type" => "thought",
                "signature" => "sig_a",
                "summary" => [%{"type" => "text", "text" => "Initial plan"}]
              },
              %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Middle"}]},
              %{"type" => "thought", "signature" => "sig_b"},
              %{"type" => "function_call", "id" => "fc_2", "name" => "lookup", "arguments" => %{}}
            ]
          },
          model,
          Context.new([Context.user("Go")])
        )

      body2 =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("Go"),
            %{resp2.message | metadata: %{}},
            Context.tool_result("fc_2", "lookup", "ok")
          ]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "thought",
                 "signature" => "sig_a",
                 "summary" => [%{"type" => "text", "text" => "Initial plan"}]
               },
               %{
                 "type" => "model_output",
                 "content" => [%{"type" => "text", "text" => "Middle"}]
               },
               %{"type" => "thought", "signature" => "sig_b"},
               %{"type" => "function_call", "id" => "fc_2"},
               %{"type" => "function_result", "call_id" => "fc_2"}
             ] = body2["input"]
    end

    test "preserves summaryless reasoning details and does not steal reserved later thinking signatures" do
      summaryless_first_msg = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "thought A", metadata: %{}},
          %ContentPart{type: :thinking, text: "thought B", metadata: %{}}
        ],
        reasoning_details: [
          %Message.ReasoningDetails{text: nil, signature: "sig_A"},
          %Message.ReasoningDetails{text: "thought B", signature: "sig_B"}
        ]
      }

      summaryless_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([Context.user("Q1"), summaryless_first_msg, Context.user("Q2")]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "thought",
                 "signature" => "sig_A",
                 "summary" => [%{"type" => "text", "text" => "thought A"}]
               },
               %{
                 "type" => "thought",
                 "signature" => "sig_B",
                 "summary" => [%{"type" => "text", "text" => "thought B"}]
               },
               %{"type" => "user_input"}
             ] = summaryless_body["input"]

      reserved_sig_msg = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "thought A", metadata: %{}},
          %ContentPart{type: :thinking, text: "thought B", metadata: %{signature: "sig_B"}}
        ],
        reasoning_details: [
          %Message.ReasoningDetails{text: "thought B", signature: "sig_B"}
        ]
      }

      reserved_sig_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([Context.user("Q1"), reserved_sig_msg, Context.user("Q2")]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "thought",
                 "summary" => [%{"type" => "text", "text" => "thought A"}]
               },
               %{
                 "type" => "thought",
                 "signature" => "sig_B",
                 "summary" => [%{"type" => "text", "text" => "thought B"}]
               },
               %{"type" => "user_input"}
             ] = reserved_sig_body["input"]

      duplicate_text_msg = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "shared thought", metadata: %{}},
          %ContentPart{type: :thinking, text: "shared thought", metadata: %{signature: "sig_2"}}
        ],
        reasoning_details: [
          %Message.ReasoningDetails{text: nil, signature: "sig_1"},
          %Message.ReasoningDetails{text: "shared thought", signature: "sig_2"}
        ]
      }

      duplicate_text_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([Context.user("Q1"), duplicate_text_msg, Context.user("Q2")]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "thought",
                 "signature" => "sig_1",
                 "summary" => [%{"type" => "text", "text" => "shared thought"}]
               },
               %{
                 "type" => "thought",
                 "signature" => "sig_2",
                 "summary" => [%{"type" => "text", "text" => "shared thought"}]
               },
               %{"type" => "user_input"}
             ] = duplicate_text_body["input"]

      shared_text_only_reserved_msg = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "shared thought", metadata: %{}},
          %ContentPart{type: :thinking, text: "shared thought", metadata: %{signature: "sig_2"}}
        ],
        reasoning_details: [
          %Message.ReasoningDetails{text: "shared thought", signature: "sig_2"}
        ]
      }

      shared_text_only_reserved_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([Context.user("Q1"), shared_text_only_reserved_msg, Context.user("Q2")]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "thought",
                 "summary" => [%{"type" => "text", "text" => "shared thought"}]
               },
               %{
                 "type" => "thought",
                 "signature" => "sig_2",
                 "summary" => [%{"type" => "text", "text" => "shared thought"}]
               },
               %{"type" => "user_input"}
             ] = shared_text_only_reserved_body["input"]
    end

    test "preserves function_call signatures, normalizes missing IDs, skips unsigned empty thoughts, and filters foreign/empty provider_blocks" do
      {:ok, model} = ReqLLM.model(@model_id)

      {:ok, resp} =
        InteractionsAPI.decode_interaction_body(
          %{
            "id" => "int_sig_fc",
            "status" => "requires_action",
            "steps" => [
              %{"type" => "thought"},
              %{
                "type" => "function_call",
                "name" => "lookup",
                "arguments" => %{"q" => "elixir"},
                "signature" => "sig_fc_1"
              },
              %{
                "type" => "model_output",
                "content" => [%{"type" => "custom_future_item", "payload" => %{"a" => 1}}]
              }
            ]
          },
          model,
          Context.new([Context.user("Go")])
        )

      assert resp.message.reasoning_details in [nil, []]

      assert [
               %{
                 id: "call_int_sig_fc_1",
                 function: %{metadata: %{signature: "sig_fc_1"}}
               }
             ] = ReqLLM.Response.tool_calls(resp)

      assert [
               %{
                 "type" => "function_call",
                 "id" => "call_int_sig_fc_1",
                 "name" => "lookup",
                 "signature" => "sig_fc_1"
               },
               %{
                 "type" => "model_output",
                 "content" => [%{"type" => "custom_future_item", "payload" => %{"a" => 1}}]
               }
             ] = InteractionsAPI.verified_interactions_steps(resp.message)

      assert [%ContentPart{type: :provider_block, data: %{"type" => "custom_future_item"}}] =
               resp.message.content

      replay_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("Go"),
            %{resp.message | metadata: %{}},
            Context.tool_result("call_int_sig_fc_1", "lookup", "ok")
          ]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{
                 "type" => "model_output",
                 "content" => [%{"type" => "custom_future_item", "payload" => %{"a" => 1}}]
               },
               %{
                 "type" => "function_call",
                 "id" => "call_int_sig_fc_1",
                 "name" => "lookup",
                 "signature" => "sig_fc_1"
               },
               %{"type" => "function_result", "call_id" => "call_int_sig_fc_1"}
             ] = replay_body["input"]

      mixed_assistant = %Message{
        role: :assistant,
        content: [
          ContentPart.provider_block(:google, %{"functionCall" => %{"name" => "gc"}}, %{
            api: :generate_content
          }),
          ContentPart.provider_block(:google, %{"type" => "custom_step", "v" => 1}, %{
            "provider" => "google",
            "api" => "interactions"
          })
        ]
      }

      mixed_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user([
              ContentPart.image_url("https://example.com/render.php?id=99")
            ]),
            mixed_assistant,
            Context.user("Continue")
          ]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input", "content" => [%{"type" => "image"}]},
               %{"type" => "custom_step", "v" => 1},
               %{"type" => "user_input"}
             ] = mixed_body["input"]

      foreign_handoff_body =
        InteractionsAPI.build_request_body(
          @model_id,
          Context.new([
            Context.user("First"),
            %Message{
              role: :assistant,
              content: [ContentPart.provider_block(:anthropic, %{"type" => "thinking"}, %{})]
            },
            Context.user("Second")
          ]),
          google_api: :interactions
        )

      assert [
               %{"type" => "user_input"},
               %{"type" => "model_output", "content" => [%{"type" => "text", "text" => ""}]},
               %{"type" => "user_input"}
             ] = foreign_handoff_body["input"]
    end
  end
end
