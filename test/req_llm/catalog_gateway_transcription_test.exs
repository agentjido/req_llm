defmodule ReqLLM.CatalogGatewayTranscriptionTest do
  use ExUnit.Case, async: false

  alias LLMDB.{Catalog, Model, Provider, Store}
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.CatalogGateway
  alias ReqLLM.Transcription.Result

  @transcription %{
    supported: true,
    family: "openai_transcription",
    wire_protocol: "openai_transcription",
    path: "/audio/transcriptions"
  }
  @audio {:binary, <<0, 1, 128, 255>>, "audio/wav"}

  setup_all do
    snapshot = Store.snapshot()
    opts = Store.last_opts()

    on_exit(fn ->
      if snapshot, do: Store.put!(snapshot, opts), else: Store.clear!()
    end)

    providers = [
      provider(:catalog_audio, "https://audio.example.test/api", "TEST_AUDIO_TOKEN"),
      provider(:albert, "https://albert.api.etalab.gouv.fr/v1", "ALBERT_API_KEY")
    ]

    model =
      Model.new!(%{
        provider: :catalog_audio,
        id: "speech-model",
        execution: %{
          transcription:
            Map.merge(@transcription, %{
              path: "/recognize",
              provider_model_id: "wire-speech-model"
            })
        }
      })

    albert =
      Model.new!(%{
        provider: :albert,
        id: "whisper-large-v3",
        aliases: ["openai/whisper-large-v3", "openweight-audio"],
        execution: %{
          transcription:
            Map.put(@transcription, :base_url, "https://albert.api.etalab.gouv.fr/v1")
        }
      })

    models = [model, albert]

    catalog =
      Catalog.build(providers, models, models,
        filters: %{allow: :all, deny: %{}},
        loaded_at: nil,
        digest: "catalog-gateway-transcription-test"
      )

    Store.put!(catalog, [])
    %{model: model}
  end

  test "transcribes using the catalog endpoint, bearer auth and wire model identifier",
       %{model: model} do
    ReqLLM.Test.Env.isolate!(["TEST_AUDIO_TOKEN"])
    System.put_env("TEST_AUDIO_TOKEN", "catalog-test-key")

    HTTPTest.stub(__MODULE__, fn request ->
      assert request.method == :post
      assert Request.build_url(request) == "https://audio.example.test/api/recognize"
      assert Request.get_header(request, "authorization") == "Bearer catalog-test-key"

      body = IO.iodata_to_binary(request.body)
      assert body =~ ~s(name="file"; filename="audio.wav")
      assert body =~ "content-type: audio/wav"
      assert body =~ elem(@audio, 1)
      assert_multipart_field(body, "model", "wire-speech-model")
      assert_multipart_field(body, "language", "fr")
      assert_multipart_field(body, "prompt", "Proper names")
      assert_multipart_field(body, "response_format", "json")

      HTTPTest.json(%{"text" => "Bonjour"})
    end)

    assert ReqLLM.ProviderDispatch.executable?(model, :transcription)

    assert {:ok, detailed} =
             ReqLLM.transcribe_detailed("catalog_audio:speech-model", @audio,
               language: "fr",
               provider_options: [prompt: "Proper names"],
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert detailed.result == %Result{text: "Bonjour"}
    assert detailed.call_metadata.provider == :catalog_audio
  end

  test "transcribes and preserves diarization through Albert's Whisper catalog alias" do
    ReqLLM.Test.Env.isolate!(["ALBERT_API_KEY"])
    System.put_env("ALBERT_API_KEY", "albert-test-key")

    HTTPTest.stub(__MODULE__, fn request ->
      assert Request.build_url(request) ==
               "https://albert.api.etalab.gouv.fr/v1/audio/transcriptions"

      assert Request.get_header(request, "authorization") == "Bearer albert-test-key"
      body = IO.iodata_to_binary(request.body)
      assert_multipart_field(body, "model", "whisper-large-v3")
      assert_multipart_field(body, "response_format", "diarized_json")

      HTTPTest.json(%{
        "text" => "Bonjour à tous",
        "segments" => [
          %{"text" => "Bonjour", "start" => 0.0, "end" => 1.0, "speaker" => "A"},
          %{"text" => "à tous", "start" => 1.0, "end" => 2.0}
        ]
      })
    end)

    assert {:ok, result} =
             ReqLLM.transcribe("albert:openweight-audio", @audio,
               provider_options: %{"response_format" => "diarized_json"},
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert result.text == "Bonjour à tous"
    assert result.duration_in_seconds == 2.0

    assert result.segments == [
             %{text: "Bonjour", start_second: 0.0, end_second: 1.0, speaker: "A"},
             %{text: "à tous", start_second: 1.0, end_second: 2.0}
           ]
  end

  test "rejects missing and unsupported transcription contracts before sending a request",
       %{model: model} do
    for execution <- [
          %{},
          %{transcription: %{@transcription | supported: false}},
          %{transcription: %{@transcription | wire_protocol: "stepfun_asr_sse"}}
        ] do
      model = %{model | execution: execution}

      refute ReqLLM.ProviderDispatch.executable?(model, :transcription)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.transcribe(model, @audio, api_key: "test-key")

      assert message =~ "openai_transcription"
    end
  end

  test "multipart overrides replace defaults while preserving repeated timestamp fields",
       %{model: model} do
    assert {:ok, request} =
             CatalogGateway.prepare_request(:transcription, model, elem(@audio, 1),
               api_key: "test-key",
               provider_options: %{
                 "response_format" => "verbose_json",
                 "timestamp_granularities" => ["word", "segment"]
               }
             )

    assert Keyword.get_values(request.options.form_multipart, :response_format) == [
             "verbose_json"
           ]

    assert Keyword.get_values(request.options.form_multipart, :"timestamp_granularities[]") ==
             ["word", "segment"]
  end

  defp assert_multipart_field(body, name, value) do
    assert body =~ "name=\"#{name}\"\r\n\r\n#{value}\r\n"
  end

  defp provider(id, base_url, env) do
    Provider.new!(%{
      id: id,
      runtime: %{base_url: base_url, auth: %{type: "bearer", env: [env]}}
    })
  end
end
