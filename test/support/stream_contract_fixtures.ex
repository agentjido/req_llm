defmodule ReqLLM.Test.StreamContractFixtures do
  @moduledoc """
  Fixed provider wire data for the stream and parity contracts.

  Each scenario holds one provider stream event sequence and the equivalent
  non-streaming response body. A loopback HTTP peer serves either form to the
  real provider request, transport, decode, and result paths. No request
  leaves `127.0.0.1`.
  """

  @families [:openai_chat, :openai_responses, :anthropic, :google, :bedrock_converse]
  @scenarios [:text, :reasoning, :tool_call, :usage]

  @doc "Protocol families covered by the contract."
  def families, do: @families

  @doc "Scenarios covered for each protocol family."
  def scenarios, do: @scenarios

  @doc "Inline model input for a protocol family."
  def model(:openai_chat),
    do: %{provider: :openai, id: "contract-chat", extra: %{wire: %{protocol: "openai_chat"}}}

  def model(:openai_responses),
    do: %{
      provider: :openai,
      id: "contract-responses",
      extra: %{wire: %{protocol: "openai_responses"}}
    }

  def model(:anthropic), do: %{provider: :anthropic, id: "contract-anthropic"}
  def model(:google), do: %{provider: :google, id: "contract-gemini"}
  def model(:bedrock_converse), do: %{provider: :amazon_bedrock, id: "contract.converse-model"}

  @doc "Request options that route a family to the loopback peer."
  def request_options(family, base_url) do
    [base_url: base_url, api_key: "contract-key", max_retries: 0, receive_timeout: 5_000] ++
      family_options(family)
  end

  defp family_options(:bedrock_converse),
    do: [region: "us-east-1", provider_options: [use_converse: true]]

  defp family_options(_family), do: []

  @doc "The lookup tool used by the tool scenario."
  def lookup_tool do
    ReqLLM.Tool.new!(
      name: "lookup",
      description: "Look up documentation",
      parameter_schema: [q: [type: :string, required: true]],
      callback: fn _arguments -> {:ok, "unused"} end
    )
  end

  @doc "Generation options for a scenario."
  def scenario_options(:tool_call), do: [tools: [lookup_tool()]]
  def scenario_options(_scenario), do: []

  @doc "Serves fixed events over loopback and returns the stream and its peer."
  def serve_stream(family, events, opts, mode \\ :stream) do
    peer = serve({mode, stream_content_type(family), encode_stream(family, events)})

    {:ok, response} =
      ReqLLM.stream_text(model(family), "Say hello", request_options(family, peer.url) ++ opts)

    {response, peer}
  end

  @doc "Serves the buffered body over loopback with the same prompt and options."
  def buffered_response(family, body, opts) do
    peer = serve({:json, body})

    {:ok, response} =
      ReqLLM.generate_text(model(family), "Say hello", request_options(family, peer.url) ++ opts)

    response
  end

  @chat_basic_usage %{"prompt_tokens" => 4, "completion_tokens" => 2, "total_tokens" => 6}
  @chat_detailed_usage %{
    "prompt_tokens" => 10,
    "completion_tokens" => 5,
    "total_tokens" => 15,
    "prompt_tokens_details" => %{"cached_tokens" => 3},
    "completion_tokens_details" => %{"reasoning_tokens" => 2}
  }

  @doc "Provider stream events for a family and scenario."
  def stream_events(family, scenario)

  def stream_events(:openai_chat, :text) do
    [
      chat_delta(%{"role" => "assistant", "content" => "Hel"}),
      chat_delta(%{"content" => "lo"}),
      chat_finish("stop"),
      chat_usage(@chat_basic_usage),
      "[DONE]"
    ]
  end

  def stream_events(:openai_chat, :reasoning) do
    [
      chat_delta(%{"role" => "assistant", "reasoning_content" => "Thi"}),
      chat_delta(%{"reasoning_content" => "nk"}),
      chat_delta(%{"content" => "Hello"}),
      chat_finish("stop"),
      chat_usage(@chat_basic_usage),
      "[DONE]"
    ]
  end

  def stream_events(:openai_chat, :tool_call) do
    [
      chat_delta(%{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "call_lookup",
            "type" => "function",
            "function" => %{"name" => "lookup", "arguments" => ""}
          }
        ]
      }),
      chat_delta(%{
        "tool_calls" => [%{"index" => 0, "function" => %{"arguments" => ~s({"q":)}}]
      }),
      chat_delta(%{
        "tool_calls" => [%{"index" => 0, "function" => %{"arguments" => ~s("elixir"})}}]
      }),
      chat_finish("tool_calls"),
      chat_usage(@chat_basic_usage),
      "[DONE]"
    ]
  end

  def stream_events(:openai_chat, :usage) do
    [
      chat_delta(%{"role" => "assistant", "content" => "Hello"}),
      chat_finish("stop"),
      chat_usage(@chat_detailed_usage),
      "[DONE]"
    ]
  end

  def stream_events(:openai_responses, :text) do
    responses_stream([message_item("Hello")], [
      responses_text_deltas(["Hel", "lo"])
    ])
  end

  def stream_events(:openai_responses, :reasoning) do
    responses_stream([reasoning_item(), message_item("Hello")], [
      [
        {"response.output_item.added",
         %{
           "output_index" => 0,
           "item" => %{"type" => "reasoning", "id" => "rs_1", "summary" => []}
         }},
        {"response.reasoning_summary_text.delta",
         %{"item_id" => "rs_1", "output_index" => 0, "summary_index" => 0, "delta" => "Thi"}},
        {"response.reasoning_summary_text.delta",
         %{"item_id" => "rs_1", "output_index" => 0, "summary_index" => 0, "delta" => "nk"}},
        {"response.output_item.done", %{"output_index" => 0, "item" => reasoning_item()}}
      ],
      responses_text_deltas(["Hello"], 1)
    ])
  end

  def stream_events(:openai_responses, :tool_call) do
    item = function_call_item()

    responses_stream([item], [
      [
        {"response.output_item.added",
         %{"output_index" => 0, "item" => Map.put(item, "arguments", "")}},
        {"response.function_call_arguments.delta",
         %{"item_id" => "fc_1", "output_index" => 0, "delta" => ~s({"q":)}},
        {"response.function_call_arguments.delta",
         %{"item_id" => "fc_1", "output_index" => 0, "delta" => ~s("elixir"})}},
        {"response.function_call_arguments.done",
         %{"item_id" => "fc_1", "output_index" => 0, "arguments" => ~s({"q":"elixir"})}},
        {"response.output_item.done", %{"output_index" => 0, "item" => item}}
      ]
    ])
  end

  def stream_events(:openai_responses, :usage) do
    responses_stream(
      [message_item("Hello")],
      [responses_text_deltas(["Hello"])],
      responses_usage()
    )
  end

  def stream_events(:anthropic, :text) do
    anthropic_stream(
      [
        anthropic_block(0, %{"type" => "text", "text" => ""}, [
          %{"type" => "text_delta", "text" => "Hel"},
          %{"type" => "text_delta", "text" => "lo"}
        ])
      ],
      "end_turn"
    )
  end

  def stream_events(:anthropic, :reasoning) do
    anthropic_stream(
      [
        anthropic_block(0, %{"type" => "thinking", "thinking" => ""}, [
          %{"type" => "thinking_delta", "thinking" => "Thi"},
          %{"type" => "thinking_delta", "thinking" => "nk"},
          %{"type" => "signature_delta", "signature" => "sig_1"}
        ]),
        anthropic_block(1, %{"type" => "text", "text" => ""}, [
          %{"type" => "text_delta", "text" => "Hello"}
        ])
      ],
      "end_turn"
    )
  end

  def stream_events(:anthropic, :tool_call) do
    anthropic_stream(
      [
        anthropic_block(
          0,
          %{"type" => "tool_use", "id" => "call_lookup", "name" => "lookup", "input" => %{}},
          [
            %{"type" => "input_json_delta", "partial_json" => ~s({"q":)},
            %{"type" => "input_json_delta", "partial_json" => ~s("elixir"})}
          ]
        )
      ],
      "tool_use"
    )
  end

  def stream_events(:anthropic, :usage) do
    anthropic_stream(
      [
        anthropic_block(0, %{"type" => "text", "text" => ""}, [
          %{"type" => "text_delta", "text" => "Hello"}
        ])
      ],
      "end_turn",
      anthropic_usage()
    )
  end

  def stream_events(:google, :text) do
    [
      gemini_chunk([%{"text" => "Hel"}]),
      gemini_chunk([%{"text" => "lo"}], "STOP", gemini_usage())
    ]
  end

  def stream_events(:google, :reasoning) do
    [
      gemini_chunk([%{"text" => "Think", "thought" => true}]),
      gemini_chunk([%{"text" => "Hello"}], "STOP", gemini_usage())
    ]
  end

  def stream_events(:google, :tool_call) do
    [
      gemini_chunk(
        [%{"functionCall" => %{"name" => "lookup", "args" => %{"q" => "elixir"}}}],
        "STOP",
        gemini_usage()
      )
    ]
  end

  def stream_events(:google, :usage) do
    [gemini_chunk([%{"text" => "Hello"}], "STOP", gemini_detailed_usage())]
  end

  def stream_events(:bedrock_converse, :text) do
    converse_stream(
      [
        {"contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => "Hel"}}},
        {"contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => "lo"}}},
        {"contentBlockStop", %{"contentBlockIndex" => 0}}
      ],
      "end_turn",
      converse_usage()
    )
  end

  def stream_events(:bedrock_converse, :reasoning) do
    converse_stream(
      [
        {"contentBlockDelta",
         %{"contentBlockIndex" => 0, "delta" => %{"reasoningContent" => %{"text" => "Thi"}}}},
        {"contentBlockDelta",
         %{"contentBlockIndex" => 0, "delta" => %{"reasoningContent" => %{"text" => "nk"}}}},
        {"contentBlockDelta",
         %{
           "contentBlockIndex" => 0,
           "delta" => %{"reasoningContent" => %{"signature" => "sig_1"}}
         }},
        {"contentBlockStop", %{"contentBlockIndex" => 0}},
        {"contentBlockDelta", %{"contentBlockIndex" => 1, "delta" => %{"text" => "Hello"}}},
        {"contentBlockStop", %{"contentBlockIndex" => 1}}
      ],
      "end_turn",
      converse_usage()
    )
  end

  def stream_events(:bedrock_converse, :tool_call) do
    converse_stream(
      [
        {"contentBlockStart",
         %{
           "contentBlockIndex" => 0,
           "start" => %{"toolUse" => %{"toolUseId" => "call_lookup", "name" => "lookup"}}
         }},
        {"contentBlockDelta",
         %{"contentBlockIndex" => 0, "delta" => %{"toolUse" => %{"input" => ~s({"q":)}}}},
        {"contentBlockDelta",
         %{"contentBlockIndex" => 0, "delta" => %{"toolUse" => %{"input" => ~s("elixir"})}}}},
        {"contentBlockStop", %{"contentBlockIndex" => 0}}
      ],
      "tool_use",
      converse_usage()
    )
  end

  def stream_events(:bedrock_converse, :usage) do
    converse_stream(
      [
        {"contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => "Hello"}}},
        {"contentBlockStop", %{"contentBlockIndex" => 0}}
      ],
      "end_turn",
      converse_detailed_usage()
    )
  end

  @doc "Equivalent non-streaming provider body for a family and scenario."
  def buffered_body(family, scenario)

  def buffered_body(:openai_chat, scenario) do
    message =
      case scenario do
        :reasoning ->
          %{"role" => "assistant", "content" => "Hello", "reasoning_content" => "Think"}

        :tool_call ->
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_lookup",
                "type" => "function",
                "function" => %{"name" => "lookup", "arguments" => ~s({"q":"elixir"})}
              }
            ]
          }

        _scenario ->
          %{"role" => "assistant", "content" => "Hello"}
      end

    usage = if scenario == :usage, do: @chat_detailed_usage, else: @chat_basic_usage

    %{
      "id" => "chatcmpl_1",
      "object" => "chat.completion",
      "model" => "contract-chat",
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => if(scenario == :tool_call, do: "tool_calls", else: "stop")
        }
      ],
      "usage" => usage
    }
  end

  def buffered_body(:openai_responses, scenario) do
    output =
      case scenario do
        :reasoning -> [reasoning_item(), message_item("Hello")]
        :tool_call -> [function_call_item()]
        _scenario -> [message_item("Hello")]
      end

    responses_body(
      output,
      if(scenario == :usage, do: responses_usage(), else: responses_basic_usage())
    )
  end

  def buffered_body(:anthropic, scenario) do
    {content, stop_reason} =
      case scenario do
        :reasoning ->
          {[
             %{"type" => "thinking", "thinking" => "Think", "signature" => "sig_1"},
             %{"type" => "text", "text" => "Hello"}
           ], "end_turn"}

        :tool_call ->
          {[
             %{
               "type" => "tool_use",
               "id" => "call_lookup",
               "name" => "lookup",
               "input" => %{"q" => "elixir"}
             }
           ], "tool_use"}

        _scenario ->
          {[%{"type" => "text", "text" => "Hello"}], "end_turn"}
      end

    usage =
      if scenario == :usage,
        do: Map.put(anthropic_usage(), "output_tokens", 5),
        else: %{"input_tokens" => 4, "output_tokens" => 2}

    %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => "contract-anthropic",
      "content" => content,
      "stop_reason" => stop_reason,
      "stop_sequence" => nil,
      "usage" => usage
    }
  end

  def buffered_body(:google, scenario) do
    parts =
      case scenario do
        :reasoning ->
          [%{"text" => "Think", "thought" => true}, %{"text" => "Hello"}]

        :tool_call ->
          [%{"functionCall" => %{"name" => "lookup", "args" => %{"q" => "elixir"}}}]

        _scenario ->
          [%{"text" => "Hello"}]
      end

    usage = if scenario == :usage, do: gemini_detailed_usage(), else: gemini_usage()
    gemini_chunk(parts, "STOP", usage)
  end

  def buffered_body(:bedrock_converse, scenario) do
    {content, stop_reason} =
      case scenario do
        :reasoning ->
          {[
             %{
               "reasoningContent" => %{
                 "reasoningText" => %{"text" => "Think", "signature" => "sig_1"}
               }
             },
             %{"text" => "Hello"}
           ], "end_turn"}

        :tool_call ->
          {[
             %{
               "toolUse" => %{
                 "toolUseId" => "call_lookup",
                 "name" => "lookup",
                 "input" => %{"q" => "elixir"}
               }
             }
           ], "tool_use"}

        _scenario ->
          {[%{"text" => "Hello"}], "end_turn"}
      end

    usage = if scenario == :usage, do: converse_detailed_usage(), else: converse_usage()

    %{
      "output" => %{"message" => %{"role" => "assistant", "content" => content}},
      "stopReason" => stop_reason,
      "usage" => usage,
      "metrics" => %{"latencyMs" => 10}
    }
  end

  @doc "Provider events that start a stream and then report a provider error."
  def error_stream_events(:openai_chat) do
    [
      chat_delta(%{"role" => "assistant", "content" => "Hel"}),
      %{"error" => %{"message" => "overloaded", "type" => "server_error", "code" => "overloaded"}}
    ]
  end

  def error_stream_events(:openai_responses) do
    [
      {"response.created", %{"response" => responses_envelope("in_progress", [], nil)}},
      {"response.output_text.delta",
       %{"item_id" => "msg_1", "output_index" => 0, "content_index" => 0, "delta" => "Hel"}},
      {"error",
       %{"type" => "error", "error" => %{"code" => "overloaded", "message" => "overloaded"}}}
    ]
  end

  def error_stream_events(:anthropic) do
    [
      {"message_start",
       %{
         "message" => %{
           "id" => "msg_1",
           "type" => "message",
           "role" => "assistant",
           "model" => "contract-anthropic",
           "content" => [],
           "usage" => %{"input_tokens" => 4, "output_tokens" => 1}
         }
       }},
      {"content_block_delta",
       %{"index" => 0, "delta" => %{"type" => "text_delta", "text" => "Hel"}}},
      {"error", %{"error" => %{"type" => "overloaded_error", "message" => "overloaded"}}}
    ]
  end

  def error_stream_events(:google) do
    [
      gemini_chunk([%{"text" => "Hel"}]),
      %{"error" => %{"code" => 503, "message" => "overloaded", "status" => "UNAVAILABLE"}}
    ]
  end

  def error_stream_events(:bedrock_converse) do
    [
      {:event, "messageStart", %{"role" => "assistant"}},
      {:event, "contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => "Hel"}}},
      {:exception, "throttlingException", %{"message" => "overloaded"}}
    ]
  end

  @doc "Provider events for a stream that the peer closes without a terminal event."
  def truncated_stream_events(family) do
    family
    |> error_stream_events()
    |> Enum.drop(-1)
  end

  @doc "Encodes provider events as the transport body for a family."
  def encode_stream(:bedrock_converse, events), do: Enum.map(events, &event_stream_frame/1)

  def encode_stream(_family, events), do: Enum.map(events, &sse_event/1)

  defp sse_event({name, data}),
    do: "event: #{name}\ndata: #{Jason.encode!(Map.put_new(data, "type", name))}\n\n"

  defp sse_event(data) when is_binary(data), do: "data: #{data}\n\n"
  defp sse_event(data), do: "data: #{Jason.encode!(data)}\n\n"

  defp event_stream_frame({:event, type, payload}) do
    aws_frame(
      [{":event-type", type}, {":content-type", "application/json"}, {":message-type", "event"}],
      payload
    )
  end

  defp event_stream_frame({:exception, type, payload}) do
    aws_frame(
      [
        {":exception-type", type},
        {":content-type", "application/json"},
        {":message-type", "exception"}
      ],
      payload
    )
  end

  defp aws_frame(headers, payload) do
    header_bytes =
      for {name, value} <- headers, into: <<>> do
        <<byte_size(name)::8, name::binary, 7::8, byte_size(value)::16-big, value::binary>>
      end

    body = Jason.encode!(payload)
    total = byte_size(header_bytes) + byte_size(body) + 16
    prelude = <<total::32-big, byte_size(header_bytes)::32-big>>

    message =
      <<prelude::binary, :erlang.crc32(prelude)::32-big, header_bytes::binary, body::binary>>

    <<message::binary, :erlang.crc32(message)::32-big>>
  end

  @doc "Transport content type for a streamed family response."
  def stream_content_type(:bedrock_converse), do: "application/vnd.amazon.eventstream"
  def stream_content_type(_family), do: "text/event-stream"

  @doc """
  Starts a loopback peer that accepts one request and replies with `response`.

  The peer sends `{:peer_request, ref, head}` and, for `{:hold, ...}` replies,
  `{:peer_closed, ref}` when the client releases the connection. A stepwise peer
  sends `{:peer_continued, ref}` after it attempts the second write.
  """
  def serve(response) do
    owner = self()
    ref = make_ref()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    pid =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        head = read_request(socket, "")
        send(owner, {:peer_request, ref, head})
        respond(socket, response, owner, ref)
        :gen_tcp.close(socket)
        :gen_tcp.close(listener)
      end)

    %{url: "http://127.0.0.1:#{port}", ref: ref, pid: pid}
  end

  defp respond(socket, {:stream, content_type, parts}, _owner, _ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
    :gen_tcp.send(socket, "0\r\n\r\n")
  end

  defp respond(socket, {:truncated, content_type, parts}, _owner, _ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
  end

  defp respond(socket, {:stepwise, content_type, first, second}, owner, ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(first))
    send(owner, {:peer_sent, ref})

    receive do
      {:peer_continue, ^ref} -> :ok
    end

    send_chunk(socket, IO.iodata_to_binary(second))
    :gen_tcp.send(socket, "0\r\n\r\n")
    send(owner, {:peer_continued, ref})
  end

  defp respond(socket, {:hold, content_type, parts}, owner, ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
    send(owner, {:peer_sent, ref})
    {:error, :closed} = :gen_tcp.recv(socket, 0, 10_000)
    send(owner, {:peer_closed, ref})
  end

  defp respond(socket, {:json, body}, _owner, _ref) do
    encoded = Jason.encode!(body)

    :gen_tcp.send(socket, [
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: ",
      Integer.to_string(byte_size(encoded)),
      "\r\nconnection: close\r\n\r\n",
      encoded
    ])
  end

  defp send_stream_head(socket, content_type) do
    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: #{content_type}\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n"
    )
  end

  defp send_chunk(socket, part) do
    :gen_tcp.send(socket, [Integer.to_string(byte_size(part), 16), "\r\n", part, "\r\n"])
  end

  defp read_request(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        read_body(socket, rest, content_length(head))
        head

      [_partial] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_request(socket, acc <> data)
    end
  end

  defp content_length(head) do
    case Regex.run(~r/content-length:\s*(\d+)/i, head) do
      [_, length] -> String.to_integer(length)
      _ -> 0
    end
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: :ok

  defp read_body(socket, body, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, body <> data, length)
  end

  defp chat_delta(delta) do
    %{
      "id" => "chatcmpl_1",
      "object" => "chat.completion.chunk",
      "model" => "contract-chat",
      "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => nil}]
    }
  end

  defp chat_finish(reason) do
    %{
      "id" => "chatcmpl_1",
      "object" => "chat.completion.chunk",
      "model" => "contract-chat",
      "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => reason}]
    }
  end

  defp chat_usage(usage) do
    %{
      "id" => "chatcmpl_1",
      "object" => "chat.completion.chunk",
      "model" => "contract-chat",
      "choices" => [],
      "usage" => usage
    }
  end

  defp message_item(text) do
    %{
      "type" => "message",
      "id" => "msg_1",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }
  end

  defp reasoning_item do
    %{
      "type" => "reasoning",
      "id" => "rs_1",
      "summary" => [%{"type" => "summary_text", "text" => "Think"}]
    }
  end

  defp function_call_item do
    %{
      "type" => "function_call",
      "id" => "fc_1",
      "call_id" => "call_lookup",
      "name" => "lookup",
      "arguments" => ~s({"q":"elixir"}),
      "status" => "completed"
    }
  end

  defp responses_text_deltas(deltas, output_index \\ 0) do
    added =
      {"response.output_item.added",
       %{
         "output_index" => output_index,
         "item" => %{"type" => "message", "id" => "msg_1", "role" => "assistant", "content" => []}
       }}

    text_events =
      Enum.map(deltas, fn delta ->
        {"response.output_text.delta",
         %{
           "item_id" => "msg_1",
           "output_index" => output_index,
           "content_index" => 0,
           "delta" => delta
         }}
      end)

    text = Enum.join(deltas)

    done = [
      {"response.output_text.done",
       %{
         "item_id" => "msg_1",
         "output_index" => output_index,
         "content_index" => 0,
         "text" => text
       }},
      {"response.output_item.done",
       %{"output_index" => output_index, "item" => message_item(text)}}
    ]

    [added | text_events] ++ done
  end

  defp responses_stream(output, event_groups, usage \\ nil) do
    usage = usage || responses_basic_usage()

    [{"response.created", %{"response" => responses_envelope("in_progress", [], nil)}}] ++
      List.flatten(event_groups) ++
      [{"response.completed", %{"response" => responses_envelope("completed", output, usage)}}]
  end

  defp responses_body(output, usage) do
    responses_envelope("completed", output, usage)
  end

  defp responses_envelope(status, output, usage) do
    %{
      "id" => "resp_1",
      "object" => "response",
      "model" => "contract-responses",
      "status" => status,
      "output" => output,
      "usage" => usage
    }
  end

  defp responses_basic_usage,
    do: %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}

  defp responses_usage do
    %{
      "input_tokens" => 10,
      "output_tokens" => 5,
      "total_tokens" => 15,
      "input_tokens_details" => %{"cached_tokens" => 3},
      "output_tokens_details" => %{"reasoning_tokens" => 2}
    }
  end

  defp anthropic_stream(
         blocks,
         stop_reason,
         usage \\ %{"input_tokens" => 4, "output_tokens" => 1}
       ) do
    output_tokens = if Map.has_key?(usage, "cache_read_input_tokens"), do: 5, else: 2

    [
      {"message_start",
       %{
         "message" => %{
           "id" => "msg_1",
           "type" => "message",
           "role" => "assistant",
           "model" => "contract-anthropic",
           "content" => [],
           "stop_reason" => nil,
           "stop_sequence" => nil,
           "usage" => usage
         }
       }}
    ] ++
      List.flatten(blocks) ++
      [
        {"message_delta",
         %{
           "delta" => %{"stop_reason" => stop_reason, "stop_sequence" => nil},
           "usage" => %{"output_tokens" => output_tokens}
         }},
        {"message_stop", %{}}
      ]
  end

  defp anthropic_block(index, start, deltas) do
    [{"content_block_start", %{"index" => index, "content_block" => start}}] ++
      Enum.map(deltas, &{"content_block_delta", %{"index" => index, "delta" => &1}}) ++
      [{"content_block_stop", %{"index" => index}}]
  end

  defp anthropic_usage do
    %{
      "input_tokens" => 10,
      "output_tokens" => 1,
      "cache_read_input_tokens" => 3,
      "cache_creation_input_tokens" => 2
    }
  end

  defp gemini_chunk(parts, finish_reason \\ nil, usage \\ nil) do
    candidate =
      %{"content" => %{"role" => "model", "parts" => parts}, "index" => 0}
      |> put_present("finishReason", finish_reason)

    %{
      "candidates" => [candidate],
      "modelVersion" => "contract-gemini",
      "responseId" => "gemini_1"
    }
    |> put_present("usageMetadata", usage)
  end

  defp gemini_usage,
    do: %{"promptTokenCount" => 4, "candidatesTokenCount" => 2, "totalTokenCount" => 6}

  defp gemini_detailed_usage do
    %{
      "promptTokenCount" => 10,
      "candidatesTokenCount" => 3,
      "thoughtsTokenCount" => 2,
      "cachedContentTokenCount" => 3,
      "totalTokenCount" => 15
    }
  end

  defp converse_stream(events, stop_reason, usage) do
    [{:event, "messageStart", %{"role" => "assistant"}}] ++
      Enum.map(events, fn {type, payload} -> {:event, type, payload} end) ++
      [
        {:event, "messageStop", %{"stopReason" => stop_reason}},
        {:event, "metadata", %{"usage" => usage, "metrics" => %{"latencyMs" => 10}}}
      ]
  end

  defp converse_usage, do: %{"inputTokens" => 4, "outputTokens" => 2, "totalTokens" => 6}

  defp converse_detailed_usage do
    %{
      "inputTokens" => 10,
      "outputTokens" => 5,
      "totalTokens" => 15,
      "cacheReadInputTokens" => 3,
      "cacheWriteInputTokens" => 2
    }
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
