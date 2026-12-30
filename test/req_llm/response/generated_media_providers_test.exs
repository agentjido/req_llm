defmodule ReqLLM.Response.GeneratedMediaProvidersTest do
  use ExUnit.Case, async: true
  import ReqLLM.Test.GeneratedMediaHelpers
  alias ReqLLM.{Context, Providers, Response, StreamChunk, StreamResponse}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Providers.{AmazonBedrock, Azure, GoogleVertex, Meta}

  @image %{
    "type" => "image_generation_call",
    "id" => "ig",
    "status" => "completed",
    "result" => "AQI=",
    "output_format" => "png"
  }
  @result %{"id" => "r", "status" => "completed", "output" => [@image]}
  @inline %{"inlineData" => %{"mimeType" => "image/png", "data" => "AQI="}}
  @gemini %{
    "candidates" => [
      %{"content" => %{"role" => "model", "parts" => [@inline]}, "finishReason" => "STOP"}
    ]
  }
  @capture [capture_generated_media: true]

  defp provider_model(id) do
    examples = %{
      amazon_bedrock: "openai.gpt-oss-120b",
      azure: "gpt-4o",
      google_vertex: "gemini-2.5-flash"
    }

    %LLMDB.Model{provider: id, id: Map.get(examples, id, "example")}
  end

  test "every built-in provider preserves the local option during chat option processing" do
    context = Context.new([Context.user("Draw.")])

    for id <- Providers.list(),
        module = Providers.get!(id),
        String.starts_with?(Atom.to_string(module), "Elixir.ReqLLM.Providers.") do
      model = provider_model(id)
      opts = [context: context, api_key: "synthetic"]

      assert {:ok, result} =
               ReqLLM.Provider.Options.process(module, :chat, model, @capture ++ opts)

      assert result[:capture_generated_media] == true, "missing capture setting on #{inspect(id)}"
    end
  end

  test "every registered provider's response builder preserves canonical media without model lookup" do
    parts = [
      ContentPart.image("image"),
      ContentPart.file("bytes", "file.txt", "text/plain"),
      ContentPart.image_url("https://example.invalid/image"),
      ContentPart.video_url("https://example.invalid/video")
    ]

    chunks = Enum.map(parts, &StreamChunk.content_part/1)

    for id <- Providers.list() do
      model = provider_model(id)

      builder = ResponseBuilder.for_model(model)

      assert {:ok, response} =
               builder.build_response(chunks, %{finish_reason: :stop},
                 context: Context.new([]),
                 model: model
               )

      assert Enum.map(Response.generated_media(response), &%{&1 | metadata: %{}}) == parts,
             "missing media on #{inspect(id)}"

      assert {:ok, text} =
               builder.build_response([StreamChunk.text("ok")], %{finish_reason: :stop},
                 context: Context.new([]),
                 model: model
               )

      assert Response.generated_media(text) == []
    end
  end

  for {provider, model, opts} <- [
        {Azure,
         %LLMDB.Model{
           provider: :azure,
           id: "gpt-5",
           extra: %{wire: %{protocol: "openai_responses"}}
         },
         [api_key: "synthetic", base_url: "https://example.invalid/openai", deployment: "test"]},
        {AmazonBedrock,
         %LLMDB.Model{
           provider: :amazon_bedrock,
           id: "openai.gpt-5.6-terra",
           extra: %{provider: %{shape: "responses"}}
         }, [api_key: "synthetic", region: "eu-west-1", provider_options: [endpoint: :mantle]]},
        {Meta, %LLMDB.Model{provider: :meta, id: "muse-spark-1.1"}, [api_key: "synthetic"]}
      ] do
    test "#{inspect(provider)} retains Responses calls across the prepared and streamed routes" do
      provider = unquote(provider)
      model = unquote(Macro.escape(model))
      opts = unquote(Macro.escape(opts))
      response = prepared(provider, model, @result, @capture ++ opts)
      assert [] == Response.generated_media(prepared(provider, model, @result, opts))
      assert [%{data: <<1, 2>>, media_type: "image/png"}] = Response.generated_media(response)

      events = [
        %{"type" => "response.output_item.done", "item" => @image, "output_index" => 0},
        %{"type" => "response.completed", "response" => @result}
      ]

      assert_parity(response, fn -> stream(provider, model, events, @capture ++ opts) end)
      assert {:ok, default} = StreamResponse.to_response(stream(provider, model, events, opts))
      assert Response.generated_media(default) == []
    end
  end

  test "Vertex Gemini captures visible parts in both paths and ignores thought images" do
    model = %LLMDB.Model{provider: :google_vertex, id: "gemini-2.5-flash-image"}
    opts = [access_token: "synthetic", project_id: "example"]

    body =
      put_in(@gemini, ["candidates", Access.at(0), "content", "parts"], [
        Map.put(@inline, "thought", true),
        @inline
      ])

    assert [] == Response.generated_media(prepared(GoogleVertex, model, body, opts))
    response = prepared(GoogleVertex, model, body, @capture ++ opts)
    assert [%{data: <<1, 2>>, media_type: "image/png"}] = Response.generated_media(response)
    assert_parity(response, fn -> stream(GoogleVertex, model, [body], @capture ++ opts) end)
  end

  test "hosted Anthropic results preserve references, tool blocks and service boundaries" do
    output = %{"type" => "bash_code_execution_output", "file_id" => "generated"}

    block = %{
      "type" => "bash_code_execution_tool_result",
      "tool_use_id" => "srv",
      "content" => %{"type" => "bash_code_execution_result", "content" => [output]}
    }

    body = %{"id" => "msg", "content" => [block], "stop_reason" => "end_turn"}

    events = [
      %{"type" => "content_block_start", "index" => 0, "content_block" => block},
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}},
      %{"type" => "message_stop"}
    ]

    for {provider, model, opts} <- [
          {Azure, %LLMDB.Model{provider: :azure, id: "claude-3-5-sonnet-20241022"},
           [api_key: "synthetic", base_url: "https://example.invalid/openai", deployment: "test"]},
          {AmazonBedrock,
           %LLMDB.Model{provider: :amazon_bedrock, id: "anthropic.claude-3-haiku-20240307-v1:0"},
           [api_key: "synthetic", region: "eu-west-1", provider_options: [endpoint: :mantle]]},
          {GoogleVertex, %LLMDB.Model{provider: :google_vertex, id: "claude-haiku-4-5@20251001"},
           [access_token: "synthetic", project_id: "example"]}
        ] do
      response = prepared(provider, model, body, @capture ++ opts)
      assert [%{file_id: "generated"} = file] = Response.generated_media(response)
      refute ContentPart.owned_file?(file)
      assert [%{type: :provider_block, data: ^block}] = response.message.content
      assert_parity(response, fn -> stream(provider, model, events, @capture ++ opts) end)
    end
  end

  test "Vertex sends only requested modalities with capture enabled" do
    model = %LLMDB.Model{provider: :google_vertex, id: "gemini-2.5-flash-image"}

    opts = [access_token: "synthetic", project_id: "example"]
    image = [provider_options: [response_modalities: ["IMAGE"]]]
    context = Context.new([Context.user("Draw.")])

    for {extra, expected} <- [{image, nil}, {@capture, nil}, {@capture ++ image, ["IMAGE"]}] do
      assert {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, extra ++ opts)

      assert {:ok, streamed} =
               GoogleVertex.attach_stream(model, context, extra ++ opts, ReqLLM.Finch)

      for raw <- [Jason.encode!(request.options[:json]), streamed.body] do
        assert get_in(Jason.decode!(raw), ["generationConfig", "responseModalities"]) == expected
        refute raw =~ "capture_generated_media"
      end
    end
  end

  defp prepared(provider, model, payload, opts) do
    assert {:ok, request} = provider.prepare_request(:chat, model, "Draw.", opts)

    {_, %Req.Response{body: %Response{} = response}} =
      provider.decode_response({request, %Req.Response{status: 200, body: payload}})

    response
  end
end
