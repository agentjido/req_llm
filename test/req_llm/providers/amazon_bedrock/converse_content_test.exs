defmodule ReqLLM.Providers.AmazonBedrock.ConverseContentTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.AmazonBedrock.Converse

  describe "reasoning round-trip" do
    alias ReqLLM.Message.ReasoningDetails

    defp tool_call, do: ReqLLM.ToolCall.new("call_1", "get_weather", "{}")

    test "replays signed reasoning before assistant content" do
      details = [
        %ReasoningDetails{
          text: "thought",
          signature: "sig",
          encrypted?: true,
          provider: :amazon_bedrock,
          index: 0
        },
        %ReasoningDetails{text: "unsigned", signature: nil, provider: :amazon_bedrock, index: 1}
      ]

      context = %ReqLLM.Context{
        messages: [
          %Message{role: :user, content: "Hi"},
          %Message{
            role: :assistant,
            content: "Calling",
            tool_calls: [tool_call()],
            reasoning_details: details
          },
          %Message{role: :tool, tool_call_id: "call_1", content: "sunny"}
        ]
      }

      result = Converse.format_request("test-model", context, [])
      [_, assistant, _] = result["messages"]

      assert [
               %{
                 "reasoningContent" => %{
                   "reasoningText" => %{"text" => "thought", "signature" => "sig"}
                 }
               },
               %{"text" => "Calling"},
               %{"toolUse" => _}
             ] = assistant["content"]
    end

    test "replays redacted reasoning" do
      details = [
        %ReasoningDetails{
          encrypted?: true,
          provider: :amazon_bedrock,
          index: 0,
          provider_data: %{"redactedContent" => "abc="}
        }
      ]

      context = %ReqLLM.Context{
        messages: [
          %Message{role: :user, content: "Hi"},
          %Message{role: :assistant, content: "Done", reasoning_details: details}
        ]
      }

      result = Converse.format_request("test-model", context, [])
      [_, assistant] = result["messages"]

      assert assistant["content"] == [
               %{"reasoningContent" => %{"redactedContent" => "abc="}},
               %{"text" => "Done"}
             ]
    end

    test "does not replay thinking parts without reasoning details" do
      context = %ReqLLM.Context{
        messages: [
          %Message{role: :user, content: "Hi"},
          %Message{
            role: :assistant,
            content: [ContentPart.thinking("x"), ContentPart.text("Done")]
          }
        ]
      }

      result = Converse.format_request("test-model", context, [])
      [_, assistant] = result["messages"]

      assert assistant["content"] == [%{"text" => "Done"}]
    end

    test "parses reasoningContent into thinking content and reasoning details" do
      response_body = %{
        "output" => %{
          "message" => %{
            "role" => "assistant",
            "content" => [
              %{
                "reasoningContent" => %{
                  "reasoningText" => %{"text" => "thought", "signature" => "sig"}
                }
              },
              %{"reasoningContent" => %{"redactedContent" => "abc="}},
              %{"text" => "Answer"}
            ]
          }
        },
        "stopReason" => "end_turn"
      }

      {:ok, result} = Converse.parse_response(response_body, model: "test-model")

      assert [
               %ContentPart{type: :thinking, text: "thought"},
               %ContentPart{type: :text, text: "Answer"}
             ] =
               result.message.content

      assert [
               %ReasoningDetails{
                 text: "thought",
                 signature: "sig",
                 encrypted?: true,
                 provider: :amazon_bedrock,
                 format: "bedrock-converse-v1",
                 index: 0
               },
               %ReasoningDetails{
                 text: nil,
                 signature: nil,
                 encrypted?: true,
                 index: 1,
                 provider_data: %{"redactedContent" => "abc="}
               }
             ] = result.message.reasoning_details
    end

    test "does not replay reasoning from other providers" do
      details = [
        %ReasoningDetails{
          text: "thought",
          signature: "sig",
          encrypted?: true,
          provider: :google,
          index: 0
        },
        %ReasoningDetails{
          text: "kept",
          signature: "sig2",
          encrypted?: true,
          provider: :anthropic,
          index: 1
        }
      ]

      context = %ReqLLM.Context{
        messages: [
          %Message{role: :user, content: "Hi"},
          %Message{role: :assistant, content: "Done", reasoning_details: details}
        ]
      }

      result = Converse.format_request("test-model", context, [])
      [_, assistant] = result["messages"]

      assert [
               %{
                 "reasoningContent" => %{
                   "reasoningText" => %{"text" => "kept", "signature" => "sig2"}
                 }
               },
               %{"text" => "Done"}
             ] = assistant["content"]
    end

    test "flushes reasoning blocks that never stopped" do
      events = [
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"text" => "thought"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"signature" => "sig"}}
          }
        }
      ]

      {_chunks, state} =
        Enum.flat_map_reduce(
          events,
          Converse.init_stream_state(),
          &Converse.decode_stream_event/2
        )

      {[chunk], state} = Converse.flush_stream_state(state)

      assert %ReqLLM.StreamChunk{
               metadata: %{
                 reasoning_details: [%ReasoningDetails{text: "thought", signature: "sig"}]
               }
             } =
               chunk

      assert Converse.flush_stream_state(state) == {[], state}
    end

    test "numbers reasoning details independently of text block indices" do
      events = [
        %{"contentBlockDelta" => %{"contentBlockIndex" => 0, "delta" => %{"text" => "Hi"}}},
        %{"contentBlockStop" => %{"contentBlockIndex" => 0}},
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 3,
            "delta" => %{"reasoningContent" => %{"text" => "a"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 3,
            "delta" => %{"reasoningContent" => %{"signature" => "s1"}}
          }
        },
        %{"contentBlockStop" => %{"contentBlockIndex" => 3}},
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 5,
            "delta" => %{"reasoningContent" => %{"text" => "b"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 5,
            "delta" => %{"reasoningContent" => %{"signature" => "s2"}}
          }
        },
        %{"contentBlockStop" => %{"contentBlockIndex" => 5}}
      ]

      {chunks, _state} =
        Enum.flat_map_reduce(
          events,
          Converse.init_stream_state(),
          &Converse.decode_stream_event/2
        )

      indices =
        for %ReqLLM.StreamChunk{type: :meta, metadata: %{reasoning_details: [detail]}} <- chunks,
            do: detail.index

      assert indices == [0, 1]
    end

    test "streams reasoning deltas and emits details on contentBlockStop" do
      events = [
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"text" => "tho"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"text" => "ught"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"signature" => "sig"}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 0,
            "delta" => %{"reasoningContent" => %{"signature" => "_test"}}
          }
        },
        %{"contentBlockStop" => %{"contentBlockIndex" => 0}},
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 1,
            "delta" => %{"reasoningContent" => %{"redactedContent" => Base.encode64("a")}}
          }
        },
        %{
          "contentBlockDelta" => %{
            "contentBlockIndex" => 1,
            "delta" => %{"reasoningContent" => %{"redactedContent" => Base.encode64("b")}}
          }
        },
        %{"contentBlockStop" => %{"contentBlockIndex" => 1}},
        %{"contentBlockDelta" => %{"contentBlockIndex" => 2, "delta" => %{"text" => "Answer"}}},
        %{"contentBlockStop" => %{"contentBlockIndex" => 2}}
      ]

      {chunks, _state} =
        Enum.flat_map_reduce(events, Converse.init_stream_state(), fn event, state ->
          Converse.decode_stream_event(event, state)
        end)

      assert [
               %ReqLLM.StreamChunk{type: :thinking, text: "tho"},
               %ReqLLM.StreamChunk{type: :thinking, text: "ught"},
               %ReqLLM.StreamChunk{type: :meta, metadata: %{reasoning_details: [signed]}},
               %ReqLLM.StreamChunk{type: :meta, metadata: %{reasoning_details: [redacted]}},
               %ReqLLM.StreamChunk{type: :content, text: "Answer"}
             ] = chunks

      assert %ReasoningDetails{text: "thought", signature: "sig_test", encrypted?: true, index: 0} =
               signed

      expected_redacted = Base.encode64("ab")

      assert %ReasoningDetails{
               text: nil,
               index: 1,
               provider_data: %{"redactedContent" => ^expected_redacted}
             } =
               redacted
    end
  end

  describe "guard content" do
    defp guarded_request(parts) do
      context = %ReqLLM.Context{messages: [%Message{role: :user, content: parts}]}
      Converse.format_request("test-model", context, [])
    end

    test "wraps a guarded text part" do
      result = guarded_request([ContentPart.text("Hi", %{guard_content: true})])

      assert hd(result["messages"])["content"] == [
               %{"guardContent" => %{"text" => %{"text" => "Hi"}}}
             ]
    end

    test "carries qualifiers as strings" do
      result =
        guarded_request([
          ContentPart.text("Paris is in France.", %{
            guard_content: %{qualifiers: [:grounding_source, "query"]}
          })
        ])

      assert hd(result["messages"])["content"] == [
               %{
                 "guardContent" => %{
                   "text" => %{
                     "text" => "Paris is in France.",
                     "qualifiers" => ["grounding_source", "query"]
                   }
                 }
               }
             ]
    end

    test "accepts string keys" do
      result =
        guarded_request([
          ContentPart.text("Hi", %{"guard_content" => %{"qualifiers" => ["query"]}})
        ])

      assert [%{"guardContent" => %{"text" => %{"qualifiers" => ["query"]}}}] =
               hd(result["messages"])["content"]
    end

    test "wraps guarded png and jpeg images" do
      for {media_type, format} <- [{"image/png", "png"}, {"image/jpeg", "jpeg"}] do
        result =
          guarded_request([ContentPart.image(<<1, 2>>, media_type, %{guard_content: true})])

        assert hd(result["messages"])["content"] == [
                 %{
                   "guardContent" => %{
                     "image" => %{"format" => format, "source" => %{"bytes" => "AQI="}}
                   }
                 }
               ]
      end
    end

    test "guards system message parts" do
      context = %ReqLLM.Context{
        messages: [
          %Message{
            role: :system,
            content: [
              ContentPart.text("Only list songs.", %{guard_content: true}),
              ContentPart.text("Be brief.")
            ]
          },
          %Message{role: :user, content: "Hi"}
        ]
      }

      result = Converse.format_request("test-model", context, [])

      assert result["system"] == [
               %{"guardContent" => %{"text" => %{"text" => "Only list songs."}}},
               %{"text" => "Be brief."}
             ]
    end

    test "leaves unguarded parts alone" do
      result =
        guarded_request([
          ContentPart.text("plain"),
          ContentPart.text("off", %{guard_content: false})
        ])

      assert hd(result["messages"])["content"] == [%{"text" => "plain"}, %{"text" => "off"}]
    end

    test "raises on guarded tool result parts" do
      context = %ReqLLM.Context{
        messages: [
          %Message{role: :user, content: "Hi"},
          %Message{
            role: :assistant,
            content: [],
            tool_calls: [ReqLLM.ToolCall.new("call_1", "get_weather", "{}")]
          },
          %Message{
            role: :tool,
            tool_call_id: "call_1",
            content: [ContentPart.text("sunny", %{guard_content: true})]
          }
        ]
      }

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/tool results/, fn ->
        Converse.format_request("test-model", context, [])
      end
    end

    test "raises on malformed hints" do
      for metadata <- [
            %{guard_content: "yes"},
            %{guard_content: %{qualifiers: "query"}},
            %{guard_content: %{qualifiers: [1]}}
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          guarded_request([ContentPart.text("Hi", metadata)])
        end
      end
    end

    test "raises on guarded parts that cannot be encoded" do
      for part <- [
            ContentPart.text("", %{guard_content: true}),
            ContentPart.image_url("https://example.com/a.png", %{guard_content: true})
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, ~r/non-empty text or image/, fn ->
          guarded_request([part])
        end
      end
    end

    test "raises on guarded images that AWS does not accept" do
      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        guarded_request([ContentPart.image(<<1>>, "image/gif", %{guard_content: true})])
      end

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        guarded_request([
          ContentPart.image(<<1>>, "image/png", %{guard_content: %{qualifiers: [:query]}})
        ])
      end
    end
  end

  describe "documents and video" do
    @pdf "%PDF-1.4 test"

    test "sends a file part as a document block" do
      part = ContentPart.file(@pdf, "MyDocument.pdf", "application/pdf")

      assert encode_part(part) == %{
               "document" => %{
                 "format" => "pdf",
                 "name" => "MyDocument",
                 "source" => %{"bytes" => Base.encode64(@pdf)}
               }
             }
    end

    test "infers the format from the filename when the media type is the default" do
      assert %{"video" => %{"format" => "mp4"}} =
               encode_part(ContentPart.file("AQI=", "clip.mp4"))

      assert %{"document" => %{"format" => "pdf"}} =
               encode_part(ContentPart.file(@pdf, "report.pdf"))
    end

    test "prefers the media type over the filename extension" do
      part = ContentPart.file("a,b", "export.bin", "text/csv")

      assert %{"document" => %{"format" => "csv"}} = encode_part(part)
    end

    test "ignores media type parameters" do
      part = ContentPart.file("notes", "notes.txt", "text/plain; charset=utf-8")

      assert %{"document" => %{"format" => "txt"}} = encode_part(part)
    end

    test "passes unknown formats through for Amazon to refuse" do
      assert %{"document" => %{"format" => "rtf"}} =
               encode_part(ContentPart.file("x", "notes.rtf"))
    end

    test "names a document from its title metadata or its filename and passes context" do
      part = %{
        ContentPart.file(@pdf, "Q3_report.v2.pdf")
        | metadata: %{title: "Quarterly report (Q3)", context: "Sales figures"}
      }

      assert %{"document" => %{"name" => "Quarterly report (Q3)", "context" => "Sales figures"}} =
               encode_part(part)

      assert %{"document" => %{"name" => "Q3 report v2"}} =
               encode_part(ContentPart.file(@pdf, "Q3_report.v2.pdf"))
    end

    test "uses a neutral name when the sanitized document name is empty" do
      assert %{"document" => %{"name" => "Document"}} =
               encode_part(ContentPart.file(@pdf, "!!!.pdf", "application/pdf"))

      part = %{
        ContentPart.file(@pdf, "report.pdf", "application/pdf")
        | metadata: %{title: "!!!"}
      }

      assert %{"document" => %{"name" => "Document"}} = encode_part(part)
    end

    test "rejects a document without a related text prompt" do
      context = %ReqLLM.Context{
        messages: [
          %Message{
            role: :user,
            content: [ContentPart.file(@pdf, "report.pdf", "application/pdf")]
          }
        ]
      }

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/related text prompt/, fn ->
        Converse.format_request("test-model", context, [])
      end
    end

    test "rejects attachments in system prompts" do
      video = %{ContentPart.video_url("s3://bucket/video.mp4") | media_type: "video/mp4"}

      for part <- [
            ContentPart.file(@pdf, "report.pdf", "application/pdf"),
            ContentPart.image(<<1>>, "image/png"),
            video
          ] do
        context = %ReqLLM.Context{
          messages: [
            %Message{role: :system, content: [part]},
            %Message{role: :user, content: "Hello"}
          ]
        }

        assert_raise ReqLLM.Error.Invalid.Parameter, ~r/system prompts/, fn ->
          Converse.format_request("test-model", context, [])
        end
      end
    end

    test "enables citations on a document" do
      document = fn citations ->
        ContentPart.file(@pdf, "MyDocument.pdf", "application/pdf", %{citations: citations})
      end

      assert %{"document" => %{"citations" => %{"enabled" => true}}} =
               encode_part(document.(true))

      assert_raise ReqLLM.Error.Invalid.Parameter, fn -> encode_part(document.("yes")) end
    end

    test "reads sources from S3" do
      video = %{
        ContentPart.video_url("s3://amzn-s3-demo-bucket/myVideo", %{bucket_owner: "111122223333"})
        | media_type: "video/mp4"
      }

      assert encode_part(video) == %{
               "video" => %{
                 "format" => "mp4",
                 "source" => %{
                   "s3Location" => %{
                     "uri" => "s3://amzn-s3-demo-bucket/myVideo",
                     "bucketOwner" => "111122223333"
                   }
                 }
               }
             }

      document = %ContentPart{
        type: :file,
        url: "s3://amzn-s3-demo-bucket/myDocument",
        media_type: "application/pdf",
        metadata: %{title: "MyDocument"}
      }

      assert encode_part(document) == %{
               "document" => %{
                 "format" => "pdf",
                 "name" => "MyDocument",
                 "source" => %{"s3Location" => %{"uri" => "s3://amzn-s3-demo-bucket/myDocument"}}
               }
             }

      assert %{"image" => %{"format" => "png", "source" => %{"s3Location" => _}}} =
               encode_part(ContentPart.image_url("s3://amzn-s3-demo-bucket/photo.png"))
    end

    test "raises on sources Converse cannot fetch" do
      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        encode_part(ContentPart.image_url("https://example.com/photo.png"))
      end

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        encode_part(ContentPart.file_id("file_123"))
      end
    end

    test "sends documents inside tool results" do
      context = %ReqLLM.Context{
        messages: [
          %Message{
            role: :tool,
            tool_call_id: "call_doc",
            content: [
              ContentPart.text("Here is the file:"),
              ContentPart.file(@pdf, "MyDocument.pdf", "application/pdf")
            ]
          }
        ]
      }

      [%{"content" => [%{"toolResult" => %{"content" => content}}]}] =
        Converse.format_request("test-model", context, [])["messages"]

      assert [%{"text" => "Here is the file:"}, %{"document" => %{"name" => "MyDocument"}}] =
               content
    end

    defp encode_part(part) do
      context = %ReqLLM.Context{
        messages: [
          %Message{
            role: :user,
            content: [ContentPart.text("Describe the attachment."), part]
          }
        ]
      }

      [%{"content" => [%{"text" => "Describe the attachment."}, block]}] =
        Converse.format_request("test-model", context, [])["messages"]

      block
    end
  end
end
