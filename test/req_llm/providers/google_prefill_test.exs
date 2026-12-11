defmodule ReqLLM.Providers.GooglePrefillTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.{Google, GoogleVertex}

  for {provider, provider_id, opts} <- [
        {Google, :google, [api_key: "test"]},
        {GoogleVertex, :google_vertex,
         [access_token: "test-token", project_id: "test-project", region: "us-central1"]}
      ] do
    describe "#{provider_id} assistant prefill" do
      setup do
        model = ReqLLM.model!(unquote("#{provider_id}:gemini-3.8-flash"))

        context =
          Context.new([Context.user("Translate hello"), Context.assistant("Translation:")])

        {:ok, provider: unquote(provider), model: model, opts: unquote(opts), context: context}
      end

      for operation <- [:chat, :object] do
        test "rejects #{operation} requests before credential validation", state do
          assert {:error, %Parameter{} = error} =
                   state.provider.prepare_request(
                     unquote(operation),
                     state.model,
                     state.context,
                     []
                   )

          assert error.parameter =~ "assistant message"
          assert error.parameter =~ "prefill"
          assert error.parameter =~ "user message"
        end
      end

      test "rejects streaming requests before credential validation", state do
        assert {:error, %Parameter{} = error} =
                 state.provider.prepare_request(:chat, state.model, state.context, stream: true)

        assert error.parameter =~ "assistant message"
      end

      test "ignores trailing system messages when checking the last turn", state do
        context = Context.append(state.context, Context.system("Use French"))

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "validates loose message maps after normalization", state do
        messages = [
          %{"role" => "user", "content" => "Translate hello"},
          %{"role" => "assistant", "content" => "Translation:"}
        ]

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(:chat, state.model, messages, state.opts)
      end

      test "rejects a final assistant tool call", state do
        context = tool_context()

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "accepts history ending with a user message", state do
        context = Context.append(state.context, Context.user("Complete the translation"))

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "accepts history ending with a tool result", state do
        context =
          Context.append(tool_context(), Context.tool_result("call_1", "translate", "Bonjour"))

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "an empty user turn cannot hide an assistant prefill", state do
        context = Context.append(state.context, Context.user(""))

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "ignores an empty assistant turn after a user turn", state do
        context = Context.new([Context.user("Translate hello"), Context.assistant("")])

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "accepts an empty tool result as a user turn", state do
        context = Context.append(tool_context(), Context.tool_result("call_1", "translate", ""))

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      test "counts an image as a non-empty user turn", state do
        context =
          Context.append(
            state.context,
            Context.user([ReqLLM.Message.ContentPart.image_url("https://example.com/image.png")])
          )

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(:chat, state.model, context, state.opts)

        assert {:ok, %Request{}} =
                 state.provider.prepare_request(
                   :chat,
                   state.model,
                   context,
                   Keyword.put(state.opts, :stream, true)
                 )
      end

      for model_id <- [
            "gemini-3.5-flash-lite",
            "gemini-3.6-flash",
            "gemini-3.7-flash",
            "gemini-4-argon"
          ] do
        test "rejects prefill for #{model_id}", state do
          model = %LLMDB.Model{id: unquote(model_id), provider: state.model.provider}

          assert {:error, %Parameter{}} =
                   state.provider.prepare_request(:chat, model, state.context, [])

          assert {:error, %Parameter{}} =
                   state.provider.prepare_request(:chat, model, state.context, stream: true)
        end
      end

      for model_id <- [
            "gemini-2.5-flash",
            "gemini-3-flash-preview",
            "gemini-3.1-pro-preview",
            "gemini-3.1-flash-lite",
            "gemini-3.5-flash"
          ] do
        test "keeps prefill support for #{model_id}", state do
          model = %LLMDB.Model{id: unquote(model_id), provider: state.model.provider}

          assert {:ok, %Request{}} =
                   state.provider.prepare_request(:chat, model, state.context, state.opts)

          assert {:ok, %Request{}} =
                   state.provider.prepare_request(
                     :chat,
                     model,
                     state.context,
                     Keyword.put(state.opts, :stream, true)
                   )
        end
      end

      test "validates explicit model specs for newer Gemini models", state do
        model = %{id: "gemini-3.8-flash", provider: state.model.provider}

        assert {:error, %Parameter{}} =
                 state.provider.prepare_request(:chat, model, state.context, [])
      end

      test "generate_text returns a local parameter error", state do
        assert {:error, %Parameter{}} = ReqLLM.generate_text(state.model, state.context)
      end

      test "generate_object returns a local parameter error", state do
        schema = [translation: [type: :string, required: true]]

        assert {:error, %Parameter{}} =
                 ReqLLM.generate_object(state.model, state.context, schema)
      end

      @tag :capture_log
      test "stream_text retains the parameter error from request preparation", state do
        assert {:error, {:http_streaming_failed, {:provider_build_failed, %Parameter{}}}} =
                 ReqLLM.stream_text(state.model, state.context)
      end

      @tag :capture_log
      test "stream_object retains the parameter error from request preparation", state do
        schema = [translation: [type: :string, required: true]]

        assert {:error, {:http_streaming_failed, {:provider_build_failed, %Parameter{}}}} =
                 ReqLLM.stream_object(state.model, state.context, schema)
      end
    end
  end

  test "Vertex validation uses the provider model ID" do
    model = %LLMDB.Model{
      id: "custom-model",
      provider: :google_vertex,
      provider_model_id: "gemini-3.8-flash"
    }

    context = Context.new([Context.user("Translate hello"), Context.assistant("Translation:")])

    assert {:error, %Parameter{}} = GoogleVertex.prepare_request(:chat, model, context, [])

    assert {:error, %Parameter{}} =
             GoogleVertex.prepare_request(:chat, model, context, stream: true)
  end

  test "Vertex validation uses Gemini family metadata" do
    model = %LLMDB.Model{
      id: "custom-model",
      provider: :google_vertex,
      extra: %{family: "gemini-3.8-flash"}
    }

    context = Context.new([Context.user("Translate hello"), Context.assistant("Translation:")])

    assert {:error, %Parameter{}} = GoogleVertex.prepare_request(:chat, model, context, [])

    assert {:error, %Parameter{}} =
             GoogleVertex.prepare_request(:chat, model, context, stream: true)
  end

  test "Vertex uses the target model version instead of the alias version" do
    model = %LLMDB.Model{
      id: "gemini-3.8-flash-alias",
      provider: :google_vertex,
      provider_model_id: "gemini-2.5-flash"
    }

    context = Context.new([Context.user("Translate hello"), Context.assistant("Translation:")])
    opts = [access_token: "test-token", project_id: "test-project"]

    assert {:ok, %Request{}} = GoogleVertex.prepare_request(:chat, model, context, opts)

    assert {:ok, %Request{}} =
             GoogleVertex.prepare_request(:chat, model, context, Keyword.put(opts, :stream, true))
  end

  for model_id <- ["claude-haiku-4-5@20251001", "mistral-small-2503", "zai-org/glm-4.7-maas"] do
    test "Vertex keeps assistant prefill for #{model_id}" do
      model = vertex_model(unquote(model_id))

      context = Context.new([Context.user("Translate hello"), Context.assistant("Translation:")])
      opts = [access_token: "test-token", project_id: "test-project", region: "us-central1"]

      assert {:ok, %Request{}} = GoogleVertex.prepare_request(:chat, model, context, opts)

      assert {:ok, %Request{}} =
               GoogleVertex.prepare_request(
                 :chat,
                 model,
                 context,
                 Keyword.put(opts, :stream, true)
               )
    end
  end

  defp vertex_model("zai-org/glm-4.7-maas" = id),
    do: ReqLLM.Test.ModelFixtures.vertex_openai(id, "glm")

  defp vertex_model(id), do: ReqLLM.model!(%{provider: :google_vertex, id: id})

  defp tool_context do
    Context.new([
      Context.user("Translate hello"),
      Context.assistant("",
        tool_calls: [%{id: "call_1", name: "translate", arguments: %{"text" => "hello"}}]
      )
    ])
  end
end
