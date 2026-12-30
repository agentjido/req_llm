defmodule ReqLLM.Response.GeneratedMediaGoogleTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.GeneratedMediaHelpers

  alias ReqLLM.Providers.Google
  alias ReqLLM.Response

  @model %LLMDB.Model{provider: :google, id: "gemini-3-pro-image"}
  @older %LLMDB.Model{provider: :google, id: "gemini-2.5-flash-image"}
  @opts [capture_generated_media: true]
  @inline %{"inlineData" => %{"mimeType" => "image/png", "data" => "AQI="}}
  @signed %{"text" => "caption", "thoughtSignature" => "signed-text"}

  defp payload(parts) do
    %{
      "candidates" => [
        %{"content" => %{"role" => "model", "parts" => parts}, "finishReason" => "STOP"}
      ]
    }
  end

  test "captures visible media once and preserves signed text and usage" do
    thought = Map.put(@inline, "thought", true)
    audio = %{"inline_data" => %{"mime_type" => "audio/wav", "data" => "AwQ="}}
    malformed = %{"inlineData" => %{"mimeType" => "image/jpeg", "data" => "%%"}}
    parts = [thought, @signed, @inline, malformed, audio]
    body = payload(parts)
    default = decode(Google, @model, body)
    captured = decode(Google, @model, body, Map.new(@opts))
    assert [] == Response.generated_media(default)

    assert [
             %{type: :image, data: <<1, 2>>, media_type: "image/png"},
             %{type: :file, data: <<3, 4>>, media_type: "audio/wav"}
           ] = Response.generated_media(captured)

    assert captured.message == default.message
    assert captured.context == default.context
    assert captured.usage == default.usage
    assert Response.text(captured) == "caption"
    assert Response.images(captured) == []
    assert_parity(captured, fn -> stream(Google, @model, [body], @opts) end)
    assert_parity(default, fn -> stream(Google, @model, [body]) end)
  end

  test "image-only output uses the first candidate and keeps identical parts in separate events" do
    candidate = hd(payload([@inline, @inline])["candidates"])
    body = %{"candidates" => [candidate, candidate]}

    for model <- [@model, @older] do
      captured = decode(Google, model, body, Map.new(@opts))
      assert [%{data: <<1, 2>>}, %{data: <<1, 2>>}] = Response.generated_media(captured)

      first =
        payload([@inline])
        |> update_in(["candidates"], fn [c] -> [Map.delete(c, "finishReason")] end)

      assert_parity(captured, fn -> stream(Google, model, [first, payload([@inline])], @opts) end)
    end
  end

  test "signed tool history replays the exact original parts" do
    call = %{
      "functionCall" => %{"name" => "check", "args" => %{}, "id" => "fc"},
      "thoughtSignature" => "sig"
    }

    parts = [@signed, @inline, call]
    body = payload(parts)
    response = decode(Google, @model, body, Map.new(@opts))
    assert [%{data: <<1, 2>>}] = Response.generated_media(response)
    assert Google.ToolHistory.parts(response.message) == parts

    assert {:ok, streamed} =
             ReqLLM.StreamResponse.to_response(stream(Google, @model, [body], @opts))

    assert Google.ToolHistory.parts(streamed.message) == parts
    assert Response.generated_media(streamed) == Response.generated_media(response)
  end

  test "thought-only or malformed inline data has no capture" do
    body = payload([Map.put(@inline, "thought", true), %{"inline_data" => %{"data" => "bad!"}}])
    response = decode(Google, @model, body, Map.new(@opts))
    assert Response.generated_media(response) == []
    refute Map.has_key?(response.provider_meta, :req_llm_media)
    assert_parity(response, fn -> stream(Google, @model, [body], @opts) end)
  end

  test "generate_text only forwards explicit response modalities when capture is enabled" do
    for {local_opts, modalities, expected} <- [
          {[], [response_modalities: ["IMAGE"]], nil},
          {@opts, [], nil},
          {@opts, [response_modalities: ["IMAGE"]], ["IMAGE"]}
        ] do
      plug = fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        refute raw =~ "capture_generated_media"
        assert get_in(Jason.decode!(raw), ["generationConfig", "responseModalities"]) == expected
        Req.Test.json(conn, payload([@inline]))
      end

      opts = [
        api_key: "synthetic",
        base_url: "https://example.invalid/v1",
        req_http_options: [plug: plug],
        max_retries: 0,
        provider_options: [google_api: :generate_content] ++ modalities
      ]

      assert {:ok, response} =
               ReqLLM.generate_text("google:gemini-2.5-flash-image", "Draw.", local_opts ++ opts)

      assert length(Response.generated_media(response)) == length(local_opts)
    end
  end
end
