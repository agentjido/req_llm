defmodule ReqLLM.SpeechResponseHandlingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Speech
  alias ReqLLM.Speech.DetailedResult
  alias ReqLLM.Speech.Result

  defp stub(status, content_type, body) do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"

    Req.Test.stub(name, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type(content_type)
      |> Plug.Conn.send_resp(status, body)
    end)

    [api_key: "test-key", max_retries: 0, req_http_options: [plug: {Req.Test, name}]]
  end

  describe "bang variants" do
    test "speak!/3 and speak_detailed!/3 return the audio on success" do
      opts = stub(200, "audio/mpeg", "mp3-bytes")

      assert %Result{audio: "mp3-bytes", media_type: "audio/mpeg", format: "mp3"} =
               Speech.speak!("openai:tts-1", "Hello", opts)

      assert %DetailedResult{result: %Result{audio: "mp3-bytes"}} =
               Speech.speak_detailed!("openai:tts-1", "Hello", opts)
    end
  end

  describe "error bodies" do
    test "decodes JSON error bodies returned with the raw audio response" do
      opts = stub(400, "application/json", ~s({"error":{"message":"bad voice"}}))

      assert {:error, %ReqLLM.Error.API.Request{status: 400, response_body: body}} =
               Speech.speak("openai:tts-1", "Hello", opts)

      assert body == %{"error" => %{"message" => "bad voice"}}
    end

    test "keeps non-JSON error bodies as text" do
      opts = stub(400, "text/plain", "voice not found")

      assert {:error, %ReqLLM.Error.API.Request{status: 400, response_body: "voice not found"}} =
               Speech.speak("openai:tts-1", "Hello", opts)
    end
  end
end
