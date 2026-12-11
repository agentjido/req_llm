defmodule ReqLLM.Providers.Anthropic.RequestEncodingTest do
  @moduledoc """
  Tests Anthropic request preparation, context encoding, and structured output schemas.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Anthropic, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Anthropic

  describe "request preparation & pipeline wiring" do
    test "prepare_request creates configured request" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()
      prompt = "Hello world"
      opts = [temperature: 0.7, max_tokens: 100]

      {:ok, request} = Anthropic.prepare_request(:chat, model, prompt, opts)

      assert %Request{} = request
      assert Request.build_uri(request).path == "/v1/messages"
      assert request.method == :post
    end

    test "prepare_request adds beta header for web_fetch server tool" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      {:ok, request} =
        Anthropic.prepare_request(:chat, model, "Fetch example.com",
          api_key: "test-key",
          provider_options: [web_fetch: %{max_uses: 1}]
        )

      assert request_header(request, "anthropic-beta") == "tools-2024-05-16"
    end

    test "prepare_request supports manual anthropic beta headers via provider options" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      {:ok, request} =
        Anthropic.prepare_request(:chat, model, "Hello",
          api_key: "test-key",
          provider_options: [anthropic_beta: ["advanced-tool-use-test"]]
        )

      assert request_header(request, "anthropic-beta") == "advanced-tool-use-test"
    end

    test "prepare_request adds files beta header for uploaded file references" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user([
            ContentPart.text("Summarize this document."),
            ContentPart.file_id("file_011CNha8iCJcU1wXNR6q4V8w")
          ])
        ])

      {:ok, request} = Anthropic.prepare_request(:chat, model, context, api_key: "test-key")

      assert request_header(request, "anthropic-beta") == "files-api-2025-04-14"
    end

    test "prepare_request combines files beta header with manual beta headers" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user([
            ContentPart.text("Summarize this document."),
            ContentPart.file_id("file_011CNha8iCJcU1wXNR6q4V8w")
          ])
        ])

      {:ok, request} =
        Anthropic.prepare_request(:chat, model, context,
          api_key: "test-key",
          provider_options: [anthropic_beta: ["manual-beta-flag"]]
        )

      beta_header = request_header(request, "anthropic-beta")

      assert beta_header =~ "files-api-2025-04-14"
      assert beta_header =~ "manual-beta-flag"
    end

    test "prepare_request for :object defaults max_tokens from model output limit" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()
      context = ReqLLM.Context.new([ReqLLM.Context.user("Generate a person")])
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, request} = Anthropic.prepare_request(:object, model, context, compiled_schema: schema)

      body = decoded_request_body(request)
      assert body["max_tokens"] == model.limits.output
    end

    test "error handling for invalid configurations" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()
      prompt = "Hello world"

      {:error, error} = Anthropic.prepare_request(:unsupported, model, prompt, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      {:ok, wrong_model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               Anthropic.prepare_request(:chat, wrong_model, prompt, [])
    end
  end

  describe "body encoding & context translation" do
    test "build_body converts file_id content parts to Anthropic file sources" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      document_part =
        ContentPart.file_id("file_011CNha8iCJcU1wXNR6q4V8w", "application/pdf", %{
          title: "Quarterly report",
          context: "Uploaded once through the Anthropic Files API",
          citations: %{enabled: true}
        })

      image_part = ContentPart.file_id("file_011CPMxVD3fHLUhvTqtsQA5w", "image/png")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user([
            ContentPart.text("Compare these files."),
            document_part,
            image_part
          ])
        ])

      decoded =
        Anthropic.build_body(:chat, model, context, stream: false)
        |> decoded_request_body()

      [user_message] = decoded["messages"]
      [_text_block, document_block, image_block] = user_message["content"]

      assert document_block == %{
               "type" => "document",
               "source" => %{
                 "type" => "file",
                 "file_id" => "file_011CNha8iCJcU1wXNR6q4V8w"
               },
               "title" => "Quarterly report",
               "context" => "Uploaded once through the Anthropic Files API",
               "citations" => %{"enabled" => true}
             }

      assert image_block == %{
               "type" => "image",
               "source" => %{
                 "type" => "file",
                 "file_id" => "file_011CPMxVD3fHLUhvTqtsQA5w"
               }
             }
    end

    test "build_body consumes explicitly owned Anthropic file references" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      file_part =
        ContentPart.owned_file_id("file_owned", :anthropic,
          metadata: %{title: "Quarterly report"},
          purpose: :analysis,
          status: :active
        )

      context = ReqLLM.Context.new([ReqLLM.Context.user([file_part])])

      decoded =
        Anthropic.build_body(:chat, model, context, stream: false)
        |> decoded_request_body()

      assert [%{"content" => [block]}] = decoded["messages"]

      assert block == %{
               "type" => "document",
               "source" => %{"type" => "file", "file_id" => "file_owned"},
               "title" => "Quarterly report"
             }

      refute Jason.encode!(decoded) =~ "req_llm"
    end

    test "build_body without tools" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()
      context = context_fixture()

      body = Anthropic.build_body(:chat, model, context, stream: false)

      assert is_binary(IO.iodata_to_binary(ReqLLM.Test.Helpers.json_iodata(body)))
      decoded = decoded_request_body(body)

      assert decoded["model"] == "claude-sonnet-4-5-20250929"
      assert is_list(decoded["messages"])
      assert length(decoded["messages"]) == 1
      assert decoded["stream"] == false
      refute Map.has_key?(decoded, "tools")

      assert decoded["system"] == "You are a helpful assistant."

      [user_msg] = decoded["messages"]
      assert user_msg["role"] == "user"
      assert user_msg["content"] == "Hello, how are you?"
    end

    test "encode_request encodes multiple system messages as non-empty blocks" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("Talk like a pirate"),
          ReqLLM.Context.user("Tell me about Elixir"),
          ReqLLM.Context.system("Respond in verses")
        ])

      request = ReqLLM.Providers.Anthropic.Context.encode_request(context, model)

      assert request[:system] == [
               %{type: "text", text: "Talk like a pirate"},
               %{type: "text", text: "Respond in verses"}
             ]

      assert request[:messages] == [%{role: "user", content: "Tell me about Elixir"}]
    end

    test "encode_request drops whitespace-only system text blocks" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("\n\n"),
          ReqLLM.Context.system("Talk like a pirate"),
          ReqLLM.Context.user("Tell me about Elixir"),
          %ReqLLM.Message{
            role: :system,
            content: [
              ReqLLM.Message.ContentPart.text("\t  "),
              ReqLLM.Message.ContentPart.text("Respond in verses")
            ]
          }
        ])

      request = ReqLLM.Providers.Anthropic.Context.encode_request(context, model)

      assert request[:system] == [
               %{type: "text", text: "Talk like a pirate"},
               %{type: "text", text: "Respond in verses"}
             ]

      assert request[:messages] == [%{role: "user", content: "Tell me about Elixir"}]
    end
  end

  describe "option translation" do
    test "translate_options converts stop to stop_sequences" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      {translated_opts, []} = Anthropic.translate_options(:chat, model, stop: "STOP")
      assert Keyword.get(translated_opts, :stop_sequences) == ["STOP"]
      assert Keyword.get(translated_opts, :stop) == nil

      {translated_opts, []} = Anthropic.translate_options(:chat, model, stop: ["STOP", "END"])
      assert Keyword.get(translated_opts, :stop_sequences) == ["STOP", "END"]
      assert Keyword.get(translated_opts, :stop) == nil
    end

    test "translate_options removes unsupported parameters" do
      model = ReqLLM.Test.ModelFixtures.anthropic_sonnet_45()

      opts = [
        temperature: 0.7,
        presence_penalty: 0.1,
        frequency_penalty: 0.2,
        logprobs: true,
        response_format: %{type: "json"}
      ]

      {translated_opts, []} = Anthropic.translate_options(:chat, model, opts)

      assert Keyword.get(translated_opts, :temperature) == 0.7
      assert Keyword.get(translated_opts, :presence_penalty) == nil
      assert Keyword.get(translated_opts, :frequency_penalty) == nil
      assert Keyword.get(translated_opts, :logprobs) == nil
      assert Keyword.get(translated_opts, :response_format) == nil
    end
  end

  describe "prepare_request(:object) - context validation" do
    test "rejects json_schema structured output when context ends with assistant" do
      {:ok, schema} =
        ReqLLM.Schema.compile(answer: [type: :boolean, required: true])

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.assistant("I will inform the user if I support context pre-filling")
        ])

      {:error, error} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", context,
          compiled_schema: schema
        )

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "does not support contexts ending with an assistant message"
      assert error.parameter =~ "Append a user message requesting the structured output"
    end

    test "rejects tool_strict structured output when context ends with assistant" do
      {:ok, schema} =
        ReqLLM.Schema.compile(answer: [type: :boolean, required: true])

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.assistant("I will inform the user if I support context pre-filling")
        ])

      {:error, error} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", context,
          compiled_schema: schema,
          provider_options: [anthropic_structured_output_mode: :tool_strict]
        )

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "does not support contexts ending with an assistant message"
      assert error.parameter =~ "Append a user message requesting the structured output"
    end
  end

  describe "prepare_request(:object) - json_schema wire format" do
    test "sends the schema as output_config.format next to effort, without a beta header" do
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-opus-4-8", "Generate",
          api_key: "test-key",
          compiled_schema: schema,
          reasoning_effort: :low
        )

      body = decoded_request_body(request)

      assert body["output_config"]["effort"] == "low"
      assert body["output_config"]["format"]["type"] == "json_schema"
      assert body["output_config"]["format"]["schema"]["required"] == ["name"]
      refute Map.has_key?(body, "output_format")
      assert request_header(request, "anthropic-beta") == nil
    end
  end

  describe "prepare_request(:object) - schema constraint stripping" do
    test "strips minimum constraint from pos_integer schema in json_schema mode" do
      {:ok, schema} =
        ReqLLM.Schema.compile(
          count: [type: :pos_integer, required: true, doc: "A positive count"]
        )

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", "Generate",
          compiled_schema: schema
        )

      props = decoded_request_body(request)["output_config"]["format"]["schema"]["properties"]

      refute Map.has_key?(props["count"], "minimum")
      assert props["count"]["type"] == "integer"
    end

    test "strips maximum constraint from integer schema" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "rating" => %{"type" => "integer", "minimum" => 1, "maximum" => 5}
        }
      }

      compiled_schema = %{schema: schema}

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", "Generate",
          compiled_schema: compiled_schema
        )

      props = decoded_request_body(request)["output_config"]["format"]["schema"]["properties"]

      refute Map.has_key?(props["rating"], "minimum")
      refute Map.has_key?(props["rating"], "maximum")
    end

    test "strips minLength and maxLength from string schema" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 100}
        }
      }

      compiled_schema = %{schema: schema}

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", "Generate",
          compiled_schema: compiled_schema
        )

      props = decoded_request_body(request)["output_config"]["format"]["schema"]["properties"]

      refute Map.has_key?(props["name"], "minLength")
      refute Map.has_key?(props["name"], "maxLength")
    end

    test "recursively strips constraints from nested schemas" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "user" => %{
            "type" => "object",
            "properties" => %{
              "age" => %{"type" => "integer", "minimum" => 0, "maximum" => 150},
              "name" => %{"type" => "string", "minLength" => 1}
            }
          },
          "scores" => %{
            "type" => "array",
            "items" => %{"type" => "integer", "minimum" => 0, "maximum" => 100}
          }
        }
      }

      compiled_schema = %{schema: schema}

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", "Generate",
          compiled_schema: compiled_schema
        )

      props = decoded_request_body(request)["output_config"]["format"]["schema"]["properties"]

      refute Map.has_key?(props["user"]["properties"]["age"], "minimum")
      refute Map.has_key?(props["user"]["properties"]["age"], "maximum")
      refute Map.has_key?(props["user"]["properties"]["name"], "minLength")
      refute Map.has_key?(props["scores"]["items"], "minimum")
      refute Map.has_key?(props["scores"]["items"], "maximum")
    end

    test "strips constraints in tool_strict mode" do
      {:ok, schema} =
        ReqLLM.Schema.compile(
          value: [type: :pos_integer, required: true, doc: "A positive value"]
        )

      tool =
        ReqLLM.Tool.new!(
          name: "other_tool",
          description: "Another tool",
          parameter_schema: [x: [type: :string]],
          callback: fn _ -> {:ok, "done"} end
        )

      {:ok, request} =
        Anthropic.prepare_request(:object, "anthropic:claude-sonnet-4-5-20250929", "Generate",
          compiled_schema: schema,
          tools: [tool]
        )

      tools = decoded_request_body(request)["tools"]
      structured_tool = Enum.find(tools, fn t -> t["name"] == "structured_output" end)

      refute Map.has_key?(structured_tool["input_schema"]["properties"]["value"], "minimum")
    end
  end
end
