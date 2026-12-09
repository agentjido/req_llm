defmodule ReqLLM.ValueShapeContractTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  alias ReqLLM.Context
  alias ReqLLM.Error
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.RerankResponse
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamEvent
  alias ReqLLM.StreamResponse
  alias ReqLLM.StreamResponse.MetadataHandle
  alias ReqLLM.Tool
  alias ReqLLM.ToolCall
  alias ReqLLM.ToolResult

  @splode_base %{
    vars: [],
    path: [],
    stacktrace: nil,
    __exception__: true,
    splode: nil,
    bread_crumbs: []
  }

  @value_structs [
    {Context, [], %{messages: [], tools: []}},
    {Message, [:role],
     %{
       role: nil,
       content: [],
       name: nil,
       tool_call_id: nil,
       tool_calls: nil,
       metadata: %{},
       reasoning_details: nil
     }},
    {ContentPart, [:type],
     %{
       type: nil,
       text: nil,
       url: nil,
       data: nil,
       media_type: nil,
       filename: nil,
       file_id: nil,
       metadata: %{}
     }},
    {ReasoningDetails, [],
     %{
       text: nil,
       signature: nil,
       encrypted?: false,
       provider: nil,
       format: nil,
       index: 0,
       provider_data: %{}
     }},
    {Tool, [:callback, :description, :name],
     %{
       name: nil,
       description: nil,
       parameter_schema: [],
       callback: nil,
       compiled: nil,
       strict: false,
       provider_options: %{}
     }},
    {ToolCall, [:function, :id], %{id: nil, type: "function", function: nil}},
    {ToolResult, [], %{output: nil, metadata: %{}, content: nil}},
    {Response, [:context, :id, :model],
     %{
       id: nil,
       model: nil,
       context: nil,
       message: nil,
       object: nil,
       stream?: false,
       stream: nil,
       usage: nil,
       finish_reason: nil,
       provider_meta: %{},
       error: nil
     }},
    {Response.OutputItem, [:type], %{type: nil, data: nil, metadata: %{}}},
    {StreamResponse, [:cancel, :context, :metadata_handle, :model, :stream],
     %{stream: nil, cancel: nil, context: nil, model: nil, metadata_handle: nil}},
    {StreamChunk, [:type],
     %{
       type: nil,
       text: nil,
       name: nil,
       arguments: nil,
       metadata: %{},
       content_part: nil
     }},
    {StreamEvent, [:type], %{type: nil, data: nil, metadata: %{}}},
    {RerankResponse, [], %{id: nil, model: nil, query: nil, results: [], meta: nil}},
    {ReqLLM.Output, [:type],
     %{
       type: nil,
       schema: nil,
       element: nil,
       choices: nil,
       name: nil,
       description: nil
     }},
    {ReqLLM.Output.Result,
     [:errors, :policy, :provider_metadata, :raw, :repairs, :source, :valid?, :value, :warnings],
     %{
       value: nil,
       raw: nil,
       valid?: nil,
       errors: nil,
       warnings: nil,
       repairs: nil,
       source: nil,
       policy: nil,
       provider_metadata: nil
     }},
    {ReqLLM.Transcription.Result, [],
     %{text: "", language: nil, segments: [], duration_in_seconds: nil}},
    {ReqLLM.Transcription.DetailedResult, [:call_metadata, :result],
     %{result: nil, call_metadata: nil}},
    {ReqLLM.Speech.Result, [],
     %{audio: "", media_type: "audio/mpeg", format: "mp3", duration_in_seconds: nil}},
    {ReqLLM.Speech.DetailedResult, [:call_metadata, :result], %{result: nil, call_metadata: nil}},
    {ReqLLM.Batch.Job, [:id, :provider],
     %{provider: nil, id: nil, status: nil, output: nil, message: nil}},
    {ReqLLM.Router.Request, [:context], %{context: nil, routing_context: %{}}},
    {ReqLLM.Video.Task, [:task_id],
     %{
       task_id: nil,
       status: :queued,
       url: nil,
       file_id: nil,
       error: nil,
       model: nil,
       provider: nil,
       provider_meta: %{}
     }},
    {ReqLLM.Video.File, [:file_id],
     %{file_id: nil, url: nil, filename: nil, bytes: nil, purpose: nil, provider_meta: %{}}}
  ]

  @error_structs [
    {Error.Invalid, :invalid, :class},
    {Error.API, :api, :class},
    {Error.Validation, :validation, :class},
    {Error.Unknown, :unknown, :class},
    {Error.Invalid.Parameter, :invalid, [:parameter]},
    {Error.Invalid.Capability, :invalid, [:message, :missing]},
    {Error.Invalid.Provider, :invalid, [:message, :provider]},
    {Error.Invalid.Provider.NotImplemented, :invalid, [:provider]},
    {Error.Invalid.ProviderFileReference, :invalid,
     [:reason, :owner, :provider, :expires_at, :status]},
    {Error.Invalid.NotImplemented, :invalid, [:feature]},
    {Error.Invalid.Schema, :invalid, [:reason]},
    {Error.Invalid.Message, :invalid, [:reason, :index]},
    {Error.Invalid.MessageList, :invalid, [:reason, :received]},
    {Error.Invalid.Content, :invalid, [:reason, :received]},
    {Error.Invalid.Role, :invalid, [:role]},
    {Error.API.Request, :api,
     [
       :reason,
       :status,
       :response_body,
       :request_body,
       :cause,
       :headers,
       :provider_code,
       :kind,
       :retryable
     ]},
    {Error.API.Response, :api, [:reason, :response_body, :status, :headers]},
    {Error.API.SchemaValidation, :api, [:message, :errors, :json_path, :value]},
    {Error.API.JSONDecode, :api, [:message, :partial, :raw_response, :position]},
    {Error.API.Stream, :api, [:reason, :cause]},
    {Error.API.Timeout, :api, [:kind, :timeout]},
    {Error.Validation.Error, :validation, [:tag, :reason, :context]},
    {Error.Unknown.Unknown, :unknown, [:error]}
  ]

  setup do
    previous = Application.fetch_env(:req_llm, :redact_context)
    Application.delete_env(:req_llm, :redact_context)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :redact_context, value)
        :error -> Application.delete_env(:req_llm, :redact_context)
      end
    end)

    :ok
  end

  defp text_message(role, text), do: %Message{role: role, content: [ContentPart.text(text)]}

  defp tool_call, do: ToolCall.new("call_1", "get_weather", ~s({"city":"Paris"}))

  defp three_message_context do
    %Context{
      messages: [
        text_message(:system, "sys"),
        text_message(:user, "hello"),
        text_message(:assistant, "hi")
      ]
    }
  end

  defp tool_fixture do
    Tool.new!(
      name: "get_weather",
      description: "Get weather",
      parameter_schema: [city: [type: :string, required: true]],
      callback: &Kernel.is_map/1
    )
  end

  defp enforced_keys(module) do
    message =
      try do
        struct!(module, [])
        nil
      rescue
        error in ArgumentError -> error.message
      end

    case message && Regex.run(~r/: \[(.*)\]$/, message) do
      [_, keys] ->
        keys |> String.split(", ") |> Enum.map(&String.trim_leading(&1, ":")) |> Enum.sort()

      _ ->
        []
    end
  end

  describe "struct keys, defaults, and enforced keys" do
    for {module, enforced, defaults} <- @value_structs do
      test "#{inspect(module)} keeps its keys and defaults" do
        assert Map.from_struct(struct(unquote(module))) == unquote(Macro.escape(defaults))
      end

      test "#{inspect(module)} keeps its enforced keys" do
        expected = unquote(enforced) |> Enum.map(&Atom.to_string/1) |> Enum.sort()
        assert enforced_keys(unquote(module)) == expected
      end
    end

    test "the public value structs stay documented" do
      for {module, _enforced, _defaults} <- @value_structs do
        assert {:docs_v1, _, _, _, doc, _, _} = Code.fetch_docs(module)
        assert is_map(doc), "#{inspect(module)} must have a moduledoc"
      end
    end
  end

  describe "equality" do
    cases = [
      {"Context", :context},
      {"Message", :message},
      {"ContentPart", :part},
      {"ToolCall", :tool_call},
      {"Tool", :tool},
      {"ToolResult", :tool_result},
      {"StreamChunk", :chunk},
      {"StreamEvent", :event},
      {"RerankResponse", :rerank}
    ]

    for {label, key} <- cases do
      test "#{label} values built the same way are equal" do
        assert build(unquote(key)) == build(unquote(key))
      end
    end

    test "values that differ in one field are not equal" do
      refute text_message(:user, "a") == text_message(:user, "b")
      refute text_message(:user, "a") == text_message(:assistant, "a")
    end

    defp build(:context), do: three_message_context()
    defp build(:message), do: text_message(:user, "hello")
    defp build(:part), do: ContentPart.text("hello")
    defp build(:tool_call), do: tool_call()
    defp build(:tool), do: tool_fixture()
    defp build(:tool_result), do: %ToolResult{output: %{ok: true}, content: "ok"}
    defp build(:chunk), do: StreamChunk.tool_call("f", %{a: 1})
    defp build(:event), do: struct(StreamEvent, type: :text, data: "x")
    defp build(:rerank), do: %RerankResponse{id: "r", results: [%{index: 0, score: 0.5}]}
  end

  describe "Inspect output" do
    test "Context previews up to two messages on one line" do
      assert inspect(%Context{}) == "#Context<0 msgs: >"

      assert inspect(%Context{messages: [text_message(:user, "hello")]}) ==
               "#Context<1 msgs: user:\"hello\">"

      assert inspect(%Context{messages: Enum.take(three_message_context().messages, 2)}) ==
               "#Context<2 msgs: system:\"sys\", user:\"hello\">"
    end

    test "Context lists three or more messages on separate lines" do
      assert inspect(three_message_context()) ==
               "#Context<3 messages:\n  [0] system: \"sys\"\n  [1] user: \"hello\"\n  [2] assistant: \"hi\"\n>"
    end

    test "Message shows only role and part types" do
      assert inspect(text_message(:user, "secret")) == "#Message<:user text>"

      assert inspect(%Message{
               role: :assistant,
               content: [ContentPart.text("a"), ContentPart.thinking("b")],
               tool_calls: [tool_call()]
             }) == "#Message<:assistant text,thinking>"
    end

    test "ContentPart shows a short summary by type" do
      assert inspect(ContentPart.text("hi")) == "#ContentPart<:text \"hi\">"
      assert inspect(ContentPart.thinking("hmm")) == "#ContentPart<:thinking \"hmm\">"

      assert inspect(ContentPart.image_url("http://x/y.png")) ==
               "#ContentPart<:image_url url: http://x/y.png>"

      assert inspect(ContentPart.image(<<1, 2>>, "image/png")) ==
               "#ContentPart<:image image/png (2 bytes)>"

      assert inspect(ContentPart.file(<<1>>, "a.txt", "text/plain")) ==
               "#ContentPart<:file text/plain (1 bytes)>"
    end

    test "ToolCall shows id, name, and arguments" do
      assert inspect(tool_call()) == ~s[#ToolCall<call_1: get_weather({"city":"Paris"})>]
    end

    test "Tool shows name and parameter count" do
      assert inspect(tool_fixture()) == ~s(#Tool<"get_weather" 1 params>)
    end

    test "StreamChunk shows type and a short payload" do
      assert inspect(StreamChunk.text("hello")) == ~s(#StreamChunk<:content "hello">)
      assert inspect(StreamChunk.thinking("hmm")) == ~s(#StreamChunk<:thinking thinking: "hmm">)
      assert inspect(StreamChunk.tool_call("f", %{a: 1})) == "#StreamChunk<:tool_call f(...)>"
      assert inspect(StreamChunk.meta(%{a: 1})) == "#StreamChunk<:meta meta: a>"
    end

    test "Response uses the default struct form with compact nested values" do
      response = %Response{
        id: "r1",
        model: "openai:gpt-4o",
        context: three_message_context(),
        message: text_message(:assistant, "hi"),
        usage: %{input_tokens: 1},
        finish_reason: :stop
      }

      output = inspect(response)
      assert String.starts_with?(output, "%ReqLLM.Response{id: \"r1\", ")
      assert output =~ "#Context<3 messages:"
      assert output =~ "message: #Message<:assistant text>"
      assert output =~ "usage: %{input_tokens: 1}"
      assert output =~ "finish_reason: :stop"
    end

    test "structs without a custom Inspect use the default struct form" do
      assert inspect(struct(StreamEvent, type: :text, data: "x")) =~
               "%ReqLLM.StreamEvent{"

      assert inspect(struct(RerankResponse)) =~ "%ReqLLM.RerankResponse{"
      assert inspect(struct(StreamResponse)) =~ "%ReqLLM.StreamResponse{"
      assert inspect(%ReasoningDetails{}) =~ "%ReqLLM.Message.ReasoningDetails{"
    end
  end

  describe "Jason encoding" do
    @part_keys ~w(data type filename metadata text url file_id media_type)

    defp part_json(overrides) do
      @part_keys
      |> Map.new(fn key -> {key, nil} end)
      |> Map.put("metadata", %{})
      |> Map.merge(overrides)
    end

    defp message_json(role, parts, overrides \\ %{}) do
      Map.merge(
        %{
          "name" => nil,
          "metadata" => %{},
          "role" => role,
          "content" => parts,
          "tool_calls" => nil,
          "tool_call_id" => nil,
          "reasoning_details" => nil
        },
        overrides
      )
    end

    defp decode(value), do: value |> Jason.encode!() |> Jason.decode!()

    test "ContentPart encodes every key, with binary data as base64" do
      assert decode(ContentPart.text("hi")) == part_json(%{"type" => "text", "text" => "hi"})

      assert decode(ContentPart.image_url("http://x/y.png")) ==
               part_json(%{"type" => "image_url", "url" => "http://x/y.png"})

      assert decode(ContentPart.image(<<1, 2>>, "image/png")) ==
               part_json(%{"type" => "image", "data" => "AQI=", "media_type" => "image/png"})

      assert decode(ContentPart.file(<<1>>, "a.txt", "text/plain")) ==
               part_json(%{
                 "type" => "file",
                 "data" => "AQ==",
                 "filename" => "a.txt",
                 "media_type" => "text/plain"
               })
    end

    test "Message encodes every key with roles as strings" do
      assert decode(text_message(:user, "hello")) ==
               message_json("user", [part_json(%{"type" => "text", "text" => "hello"})])
    end

    test "Message encodes tool calls in the OpenAI function shape" do
      message = %{text_message(:assistant, "hi") | tool_calls: [tool_call()]}

      assert decode(message) ==
               message_json(
                 "assistant",
                 [part_json(%{"type" => "text", "text" => "hi"})],
                 %{
                   "tool_calls" => [
                     %{
                       "id" => "call_1",
                       "type" => "function",
                       "function" => %{
                         "name" => "get_weather",
                         "arguments" => ~s({"city":"Paris"})
                       }
                     }
                   ]
                 }
               )
    end

    test "Context encodes messages and tools" do
      assert decode(%Context{}) == %{"messages" => [], "tools" => []}

      assert decode(%Context{messages: [text_message(:user, "hello")]}) == %{
               "messages" => [
                 message_json("user", [part_json(%{"type" => "text", "text" => "hello"})])
               ],
               "tools" => []
             }
    end

    test "ReasoningDetails encodes every key" do
      assert decode(%ReasoningDetails{}) == %{
               "text" => nil,
               "signature" => nil,
               "encrypted?" => false,
               "provider" => nil,
               "format" => nil,
               "index" => 0,
               "provider_data" => %{}
             }

      assert decode(%ReasoningDetails{
               text: "t",
               signature: "s",
               provider: :anthropic,
               format: "f",
               index: 1,
               encrypted?: true,
               provider_data: %{"a" => 1}
             }) == %{
               "text" => "t",
               "signature" => "s",
               "encrypted?" => true,
               "provider" => "anthropic",
               "format" => "f",
               "index" => 1,
               "provider_data" => %{"a" => 1}
             }
    end

    test "ToolCall encodes id, type, and a nested function map" do
      assert decode(tool_call()) == %{
               "id" => "call_1",
               "type" => "function",
               "function" => %{"name" => "get_weather", "arguments" => ~s({"city":"Paris"})}
             }
    end

    test "Response encodes every key except stream" do
      response = %Response{
        id: "r1",
        model: "openai:gpt-4o",
        context: %Context{},
        message: text_message(:assistant, "hi"),
        stream: Stream.map([], & &1),
        usage: %{input_tokens: 1},
        finish_reason: :stop
      }

      assert decode(response) == %{
               "id" => "r1",
               "model" => "openai:gpt-4o",
               "context" => %{"messages" => [], "tools" => []},
               "message" =>
                 message_json("assistant", [part_json(%{"type" => "text", "text" => "hi"})]),
               "usage" => %{"input_tokens" => 1},
               "finish_reason" => "stop",
               "object" => nil,
               "provider_meta" => %{},
               "stream?" => false,
               "error" => nil
             }
    end

    test "Response.OutputItem encodes type, data, and metadata" do
      assert decode(%Response.OutputItem{type: :x, data: 1}) ==
               %{"type" => "x", "data" => 1, "metadata" => %{}}
    end

    unencodable = [
      {"Tool", :tool},
      {"ToolResult", :tool_result},
      {"StreamChunk", :chunk},
      {"StreamEvent", :event},
      {"RerankResponse", :rerank},
      {"StreamResponse", :stream_response},
      {"Output.Result", :output_result},
      {"Transcription.Result", :transcription},
      {"Speech.Result", :speech},
      {"Batch.Job", :job},
      {"Video.Task", :video_task}
    ]

    for {label, key} <- unencodable do
      test "#{label} has no Jason.Encoder and raises on encode" do
        assert_raise Protocol.UndefinedError, fn ->
          Jason.encode!(unencodable_value(unquote(key)))
        end
      end
    end

    defp unencodable_value(:tool), do: tool_fixture()
    defp unencodable_value(:tool_result), do: %ToolResult{output: 1}
    defp unencodable_value(:chunk), do: StreamChunk.text("hello")
    defp unencodable_value(:event), do: struct(StreamEvent, type: :text, data: "x")
    defp unencodable_value(:rerank), do: %RerankResponse{id: "r"}
    defp unencodable_value(:stream_response), do: struct(StreamResponse)
    defp unencodable_value(:output_result), do: struct(ReqLLM.Output.Result)
    defp unencodable_value(:transcription), do: %ReqLLM.Transcription.Result{}
    defp unencodable_value(:speech), do: %ReqLLM.Speech.Result{}
    defp unencodable_value(:job), do: %ReqLLM.Batch.Job{provider: :p, id: "1"}
    defp unencodable_value(:video_task), do: %ReqLLM.Video.Task{task_id: "t"}
  end

  describe "Context Enumerable" do
    test "enumerates messages in order" do
      context = three_message_context()
      assert Enum.map(context, & &1.role) == [:system, :user, :assistant]
      assert Enum.to_list(context) == context.messages
    end

    test "counts and tests membership over messages only" do
      context = %{three_message_context() | tools: [tool_fixture()]}
      assert Enum.count(context) == 3
      assert Enum.empty?(%Context{})
      assert Enum.member?(context, text_message(:user, "hello"))
      refute Enum.member?(context, text_message(:user, "other"))
    end

    test "supports slicing, early halt, and reduce" do
      context = three_message_context()
      assert {:ok, 3, slicer} = Enumerable.slice(context)
      assert is_function(slicer, 2)
      assert Enum.take(context, 1) == [text_message(:system, "sys")]

      assert Enum.reduce(context, [], fn message, acc -> [message.role | acc] end) ==
               [:assistant, :user, :system]
    end
  end

  describe "Context Collectable" do
    test "collects messages into an empty context in order" do
      messages = [text_message(:user, "a"), text_message(:assistant, "b")]
      assert Enum.into(messages, %Context{}) == %Context{messages: messages}
    end

    test "appends to existing messages and keeps tools" do
      tool = tool_fixture()
      base = %Context{messages: [text_message(:system, "sys")], tools: [tool]}
      collected = Enum.into([text_message(:user, "a"), text_message(:assistant, "b")], base)

      assert Enum.map(collected, & &1.role) == [:system, :user, :assistant]
      assert collected.tools == [tool]
    end

    test "collecting nothing leaves the context equal" do
      context = three_message_context()
      assert Enum.into([], context) == context
    end

    test "comprehension into a context builds a context" do
      collected = for role <- [:user, :assistant], into: %Context{}, do: text_message(role, "x")

      assert collected == %Context{
               messages: [text_message(:user, "x"), text_message(:assistant, "x")]
             }
    end
  end

  describe "usage value" do
    test "normalize/1 of an empty map returns the canonical zero shape" do
      assert ReqLLM.Usage.normalize(%{}) == %{
               input: 0,
               output: 0,
               input_tokens: 0,
               output_tokens: 0,
               total_tokens: 0,
               reasoning: 0,
               reasoning_tokens: 0,
               cache_creation: 0,
               cache_creation_tokens: 0,
               cache_read_tokens: 0,
               cache_write_tokens: 0,
               cache_write_tokens_by_ttl: nil,
               cached_input: 0,
               cached_tokens: 0,
               tool_use_input_tokens: 0,
               billing_usage_complete: true,
               usage_reported: %{input: false, output: false},
               input_includes_cached: true,
               add_reasoning_to_cost: false,
               image_usage: %{},
               tool_usage: %{}
             }
    end

    test "usage is a plain map, not a struct" do
      refute function_exported?(ReqLLM.Usage, :__struct__, 0)
      refute is_struct(ReqLLM.Usage.normalize(%{}))
    end
  end

  describe "StreamResponse.MetadataHandle" do
    test "is a process handle, not a struct" do
      refute function_exported?(MetadataHandle, :__struct__, 0)
      {:ok, handle} = MetadataHandle.start_link(fn -> %{finish_reason: :stop} end)
      assert is_pid(handle)
      MetadataHandle.stop(handle)
    end

    test "exposes start_link/1, await/1, await/2, and stop/1" do
      public =
        MetadataHandle.__info__(:functions)
        |> Keyword.drop([
          :init,
          :handle_continue,
          :handle_call,
          :handle_cast,
          :handle_info,
          :code_change,
          :terminate,
          :child_spec
        ])
        |> Enum.sort()

      assert public == [await: 1, await: 2, start_link: 1, stop: 1]
    end

    test "await returns the same metadata to repeated callers" do
      {:ok, handle} = MetadataHandle.start_link(fn -> %{finish_reason: :stop} end)
      assert MetadataHandle.await(handle) == %{finish_reason: :stop}
      assert MetadataHandle.await(handle, 1_000) == %{finish_reason: :stop}
      assert MetadataHandle.stop(handle) == :ok
      assert MetadataHandle.stop(handle) == :ok
    end
  end

  describe "error structs" do
    for {module, class, own_fields} <- @error_structs do
      test "#{inspect(module)} keeps its fields and defaults" do
        own =
          case unquote(own_fields) do
            :class -> %{errors: []}
            fields -> Map.new(fields, fn field -> {field, nil} end)
          end

        expected = @splode_base |> Map.merge(own) |> Map.put(:class, unquote(class))
        assert Map.from_struct(struct(unquote(module))) == expected
      end

      test "#{inspect(module)} is an exception with a class" do
        error = struct(unquote(module))
        assert is_exception(error)
        assert error.class == unquote(class)

        assert unquote(module).error_class?() ==
                 unquote(module) in [Error.Invalid, Error.API, Error.Validation, Error.Unknown]
      end
    end

    messages = [
      {Error.Invalid.Capability, [missing: [:tools]], "Unsupported capabilities: [:tools]"},
      {Error.Invalid.Capability, [message: "No tools", missing: [:tools]], "No tools"},
      {Error.Invalid.Provider, [message: "Custom provider text", provider: :foo],
       "Custom provider text"},
      {Error.Invalid.Provider.NotImplemented, [provider: :foo],
       "Provider not implemented (metadata-only): foo"},
      {Error.Invalid.ProviderFileReference,
       [reason: :provider_mismatch, owner: "openai", provider: "anthropic"],
       "Owned provider file belongs to openai and cannot be used with anthropic"},
      {Error.Invalid.ProviderFileReference,
       [reason: :expired, owner: "openai", expires_at: "2026-01-01T00:00:00Z"],
       "Owned openai provider file expired at 2026-01-01T00:00:00Z"},
      {Error.API.Stream, [reason: "stream broke"], "stream broke"},
      {Error.API.Timeout, [kind: :connect, timeout: 100],
       "Provider connection exceeded the timeout of 100ms"},
      {Error.API.Timeout, [kind: :receive, timeout: 200],
       "Provider transport received no data for 200ms"},
      {Error.API.Timeout, [kind: :total, timeout: 300],
       "Model call exceeded the total timeout of 300ms"},
      {Error.API.Timeout, [kind: :stream_idle, timeout: 400],
       "Model stream made no semantic progress for 400ms"}
    ]

    for {{module, fields, message}, index} <- Enum.with_index(messages) do
      test "#{inspect(module)} message case #{index}" do
        error = unquote(module).exception(unquote(fields))
        assert Exception.message(error) == unquote(message)

        assert_raise unquote(module), unquote(message), fn ->
          raise unquote(module), unquote(fields)
        end
      end
    end

    test "validation_error/3 builds a Validation.Error with the given fields" do
      error = Error.validation_error(:bad, "Bad value", field: :x)
      assert %Error.Validation.Error{tag: :bad, reason: "Bad value", context: [field: :x]} = error
      assert Exception.message(error) == "Bad value"
    end

    test "Splode wraps a list of errors in the matching class" do
      error = Error.Invalid.Parameter.exception(parameter: "x")

      assert %Error.Invalid{errors: [%Error.Invalid.Parameter{parameter: "x"}]} =
               Error.to_class([error])
    end
  end
end
