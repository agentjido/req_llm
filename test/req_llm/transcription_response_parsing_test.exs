defmodule ReqLLM.TranscriptionResponseParsingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Transcription
  alias ReqLLM.Transcription.DetailedResult
  alias ReqLLM.Transcription.Result

  defp stub(fun) do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    Req.Test.stub(name, fun)
    [api_key: "test-key", req_http_options: [plug: {Req.Test, name}]]
  end

  defp json_stub(body), do: stub(&Req.Test.json(&1, body))

  defp transcribe(opts, audio \\ {:binary, "audio", "audio/mpeg"}) do
    Transcription.transcribe("openai:whisper-1", audio, opts)
  end

  describe "audio files" do
    @tag :tmp_dir
    test "derives the uploaded media type from the file extension", %{tmp_dir: tmp_dir} do
      test_pid = self()

      opts =
        stub(fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:multipart, body})
          Req.Test.json(conn, %{"text" => "ok"})
        end)

      for {name, media_type, filename} <- [
            {"clip.WAV", "audio/wav", "audio.wav"},
            {"clip.m4a", "audio/mp4", "audio.mp4"},
            {"clip.aiff", "application/octet-stream", "audio.mp3"}
          ] do
        path = Path.join(tmp_dir, name)
        File.write!(path, "audio bytes")

        assert {:ok, %Result{text: "ok"}} = transcribe(opts, path)
        assert_receive {:multipart, body}
        assert body =~ ~s(filename="#{filename}")
        assert body =~ "content-type: #{media_type}"
      end
    end
  end

  describe "response parsing" do
    test "accepts plain text bodies" do
      opts =
        stub(fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, "Plain transcript")
        end)

      assert {:ok, %Result{text: "Plain transcript", segments: [], language: nil}} =
               transcribe(opts)
    end

    test "joins multichannel transcripts and collects their words" do
      opts =
        json_stub(%{
          "transcripts" => [
            %{
              "text" => "Left channel",
              "words" => [%{"text" => "Left", "start" => 0.0, "end" => 0.4}]
            },
            %{"text" => ""},
            %{
              "text" => "Right channel",
              "language_code" => "fr",
              "words" => [%{"word" => "Right", "start" => 0.5, "end" => 1.2}]
            }
          ]
        })

      assert {:ok, result} = transcribe(opts)
      assert result.text == "Left channel\nRight channel"
      assert result.language == "fr"
      assert result.duration_in_seconds == 1.2

      assert result.segments == [
               %{text: "Left", start_second: 0.0, end_second: 0.4},
               %{text: "Right", start_second: 0.5, end_second: 1.2}
             ]
    end

    test "returns empty text when every multichannel transcript is empty" do
      opts = json_stub(%{"transcripts" => [%{"text" => ""}, %{}]})

      assert {:ok, %Result{text: "", segments: [], language: nil, duration_in_seconds: nil}} =
               transcribe(opts)
    end
  end

  describe "bang and detailed variants" do
    test "transcribe!/3 returns the result on success" do
      opts = json_stub(%{"text" => "Hello"})

      assert %Result{text: "Hello"} =
               Transcription.transcribe!("openai:whisper-1", {:binary, "a", "audio/mpeg"}, opts)
    end

    test "transcribe_detailed!/3 returns the detailed result on success" do
      opts = json_stub(%{"text" => "Hello"})

      assert %DetailedResult{result: %Result{text: "Hello"}} =
               Transcription.transcribe_detailed!(
                 "openai:whisper-1",
                 {:binary, "a", "audio/mpeg"},
                 opts
               )
    end

    test "transcribe_detailed/2 validates the audio input" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               Transcription.transcribe_detailed("openai:whisper-1", :not_audio)

      assert parameter =~ "audio: expected a file path string"
    end
  end
end
