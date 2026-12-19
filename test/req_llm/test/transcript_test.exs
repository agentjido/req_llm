defmodule ReqLLM.Test.TranscriptTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Test.Transcript

  describe "Transcript.new/1" do
    test "creates transcript with all required fields" do
      transcript =
        Transcript.new(
          provider: :anthropic,
          model_spec: "anthropic:claude-3-haiku-20240307",
          captured_at: DateTime.utc_now(),
          request: %{
            method: "POST",
            url: "https://api.anthropic.com/v1/messages",
            headers: [{"content-type", "application/json"}],
            canonical_json: %{"model" => "claude-3-haiku-20240307"}
          },
          response_meta: %{
            status: 200,
            headers: [{"content-type", "application/json"}]
          },
          events: [
            {:status, 200},
            {:headers, [{"content-type", "application/json"}]},
            {:data, ~s({"content": "Hello"})},
            {:done, :ok}
          ]
        )

      assert transcript.provider == :anthropic
      assert transcript.model_spec == "anthropic:claude-3-haiku-20240307"
      assert length(transcript.events) == 4
    end
  end

  describe "Transcript.validate/1" do
    test "validates correct transcript" do
      transcript = valid_transcript()
      assert :ok = Transcript.validate(transcript)
    end

    test "rejects invalid provider" do
      transcript = %{valid_transcript() | provider: "not_atom"}
      assert {:error, msg} = Transcript.validate(transcript)
      assert msg =~ "provider must be an atom"
    end

    test "rejects empty model_spec" do
      transcript = %{valid_transcript() | model_spec: ""}
      assert {:error, msg} = Transcript.validate(transcript)
      assert msg =~ "model_spec"
    end

    test "rejects missing request fields" do
      transcript = %{valid_transcript() | request: %{method: "POST"}}
      assert {:error, msg} = Transcript.validate(transcript)
      assert msg =~ "request missing"
    end

    test "rejects invalid event types" do
      transcript = %{valid_transcript() | events: [{:invalid, "data"}]}
      assert {:error, msg} = Transcript.validate(transcript)
      assert msg =~ "invalid event types"
    end
  end

  describe "Transcript.streaming?/1" do
    test "returns false for single data event" do
      transcript = %{
        valid_transcript()
        | events: [
            {:status, 200},
            {:data, "single chunk"},
            {:done, :ok}
          ]
      }

      refute Transcript.streaming?(transcript)
    end

    test "returns true for multiple data events" do
      transcript = %{
        valid_transcript()
        | events: [
            {:status, 200},
            {:data, "chunk 1"},
            {:data, "chunk 2"},
            {:done, :ok}
          ]
      }

      assert Transcript.streaming?(transcript)
    end

    test "uses explicit streaming flag for single-chunk streams" do
      transcript = %{
        valid_transcript()
        | response_meta: %{status: 200, headers: [], streaming: true},
          events: [
            {:status, 200},
            {:data, "single streaming chunk"},
            {:done, :ok}
          ]
      }

      assert Transcript.streaming?(transcript)
    end
  end

  describe "Transcript.data_chunks/1" do
    test "extracts all data chunks in order" do
      transcript = %{
        valid_transcript()
        | events: [
            {:status, 200},
            {:data, "first"},
            {:headers, []},
            {:data, "second"},
            {:data, "third"},
            {:done, :ok}
          ]
      }

      assert ["first", "second", "third"] = Transcript.data_chunks(transcript)
    end
  end

  describe "Transcript.joined_data/1" do
    test "concatenates all data chunks" do
      transcript = %{
        valid_transcript()
        | events: [
            {:status, 200},
            {:data, "Hello "},
            {:data, "world"},
            {:done, :ok}
          ]
      }

      assert "Hello world" = Transcript.joined_data(transcript)
    end
  end

  describe "JSON encoding/decoding" do
    test "round-trip preserves transcript" do
      original = valid_transcript()

      json = Transcript.to_json(original)
      decoded = Transcript.from_json!(json)

      assert decoded.provider == original.provider
      assert decoded.model_spec == original.model_spec
      assert decoded.events == original.events
    end

    test "write! and read! round-trip via filesystem" do
      original = valid_transcript()
      path = Path.join(System.tmp_dir!(), "test-transcript-#{:rand.uniform(10_000)}.json")

      try do
        Transcript.write!(original, path)
        assert File.exists?(path)

        loaded = Transcript.read!(path)
        assert loaded.provider == original.provider
        assert loaded.model_spec == original.model_spec
        assert loaded.events == original.events
      after
        File.rm(path)
      end
    end

    test "read! derives provider from fixture path before URL heuristics" do
      root =
        Path.join(System.tmp_dir!(), "req-llm-transcript-#{System.unique_integer([:positive])}")

      path =
        Path.join([
          root,
          "fixtures",
          "zai",
          "glm_4_6",
          "basic.json"
        ])

      File.mkdir_p!(Path.dirname(path))

      fixture = %{
        "request" => %{
          "method" => "post",
          "url" => "https://api.z.ai/api/paas/v4/chat/completions",
          "headers" => %{},
          "canonical_json" => %{"model" => "glm-4.6"}
        },
        "response" => %{
          "status" => 200,
          "headers" => %{},
          "body" => %{"ok" => true}
        }
      }

      try do
        File.write!(path, Jason.encode!(fixture))

        loaded = Transcript.read!(path)

        assert loaded.provider == :zai
        assert loaded.model_spec == "zai:glm-4.6"
      after
        File.rm_rf(root)
      end
    end

    test "sanitizes sensitive headers" do
      transcript = %{
        valid_transcript()
        | request: %{
            method: "POST",
            url: "https://api.anthropic.com/v1/messages",
            headers: [
              {"authorization", "Bearer sk-secret-key"},
              {"x-api-key", "my-api-key"},
              {"Xi-Api-Key", "private-voice-test-secret"},
              {"X-Goog-Api-Key", "google-auth-secret"}
            ],
            canonical_json: %{}
          }
      }

      json_map = Transcript.to_map(transcript)
      headers = json_map["request"]["headers"]

      assert is_map(headers)
      assert headers["authorization"] =~ "REDACTED"
      assert headers["x-api-key"] =~ "REDACTED"
      assert headers["Xi-Api-Key"] =~ "REDACTED"
      assert headers["X-Goog-Api-Key"] =~ "REDACTED"
      refute Jason.encode!(json_map) =~ "google-auth-secret"
    end

    test "sanitizes sensitive response headers" do
      transcript = %{
        valid_transcript()
        | response_meta: %{
            status: 200,
            headers: [
              {"set-cookie", "__cf_bm=secret"},
              {"anthropic-organization-id", "org-secret"},
              {"content-type", "application/json"}
            ]
          }
      }

      json_map = Transcript.to_map(transcript)
      headers = json_map["response"]["headers"]

      assert headers["set-cookie"] =~ "REDACTED"
      assert headers["anthropic-organization-id"] =~ "REDACTED"
      assert headers["content-type"] == "application/json"
      refute Jason.encode!(json_map) =~ "__cf_bm=secret"
      refute Jason.encode!(json_map) =~ "org-secret"
    end

    test "sanitizes sensitive JSON fields" do
      transcript = %{
        valid_transcript()
        | request: %{
            method: "POST",
            url: "https://api.anthropic.com/v1/messages",
            headers: [],
            canonical_json: %{
              "api_key" => "secret",
              "model" => "claude-3-haiku-20240307"
            }
          }
      }

      json_map = Transcript.to_map(transcript)
      canonical = json_map["request"]["canonical_json"]

      assert canonical["api_key"] =~ "REDACTED"
      assert canonical["model"] == "claude-3-haiku-20240307"
    end

    test "sanitizes sensitive URL query parameters" do
      transcript = %{
        valid_transcript()
        | request: %{
            method: "POST",
            url:
              "https://generativelanguage.googleapis.com/v1beta/models/gemini:generateContent?key=AIzaSyA8A-ZQ8x7fImehoOYbWtuHelAYzGjH-bw",
            headers: [],
            canonical_json: %{}
          }
      }

      json_map = Transcript.to_map(transcript)
      url = json_map["request"]["url"]

      assert url =~ "key=[REDACTED]"
      refute url =~ "AIzaSyA8A-ZQ8x7fImehoOYbWtuHelAYzGjH-bw"
    end

    test "sanitizes multiple URL query parameters" do
      transcript = %{
        valid_transcript()
        | request: %{
            method: "POST",
            url:
              "https://api.example.com/endpoint?api_key=secret123&model=gpt-4&token=abc&other=value",
            headers: [],
            canonical_json: %{}
          }
      }

      json_map = Transcript.to_map(transcript)
      url = json_map["request"]["url"]

      assert url =~ "api_key=[REDACTED]"
      assert url =~ "token=[REDACTED]"
      assert url =~ "model=gpt-4"
      assert url =~ "other=value"
      refute url =~ "secret123"
      refute url =~ "abc"
    end

    test "preserves list-shaped canonical_json (multipart image edit requests)" do
      multipart_canonical = [
        %{name: "model", value: "gpt-image-1.5"},
        %{name: "prompt", value: "make it blue"},
        %{name: "image", file: %{filename: "in.png", content_type: "image/png", bytes: 11_793}}
      ]

      transcript = %{
        valid_transcript()
        | request: %{
            method: "POST",
            url: "https://api.openai.com/v1/images/edits",
            headers: [{"content-type", "multipart/form-data"}],
            canonical_json: multipart_canonical
          }
      }

      json_map = Transcript.to_map(transcript)
      request = json_map["request"]

      expected = [
        %{"name" => "model", "value" => "gpt-image-1.5"},
        %{"name" => "prompt", "value" => "make it blue"},
        %{
          "name" => "image",
          "file" => %{"filename" => "in.png", "content_type" => "image/png", "bytes" => 11_793}
        }
      ]

      assert is_list(request["canonical_json"])

      assert Jason.decode!(Jason.encode!(request["canonical_json"])) == expected

      decoded_body = request["body"]["b64"] |> Base.decode64!() |> Jason.decode!()
      assert decoded_body == expected
    end
  end

  describe "offline replay compatibility" do
    @tag :tmp_dir
    test "distinguishes a missing file, an empty fixture and malformed JSON", %{tmp_dir: dir} do
      path = Path.join([dir, "fixtures", "openai", "model", "missing.json"])
      File.mkdir_p!(Path.dirname(path))

      assert_raise ArgumentError, ~r/not found.*provider:openai/s, fn ->
        Transcript.read!(path)
      end

      File.write!(path, "")
      assert_raise ArgumentError, ~r/is empty.*provider:openai/s, fn -> Transcript.read!(path) end
      File.write!(path, "{")
      assert_raise Jason.DecodeError, fn -> Transcript.read!(path) end
    end

    test "legacy events retain their status, headers and exact stream bytes" do
      events = [
        %{"type" => "status", "value" => 206},
        %{"type" => "headers", "value" => %{"x-request-id" => "first"}},
        %{"type" => "data", "b64" => Base.encode64(<<0, 255>>)},
        %{"type" => "data", "b64" => Base.encode64("end")},
        %{"type" => "done"}
      ]

      transcript =
        Transcript.from_map(%{
          "provider" => "google",
          "model_spec" => "google:local",
          "request" => %{},
          "response" => %{},
          "events" => events
        })

      assert Transcript.streaming?(transcript)

      assert transcript.events == [
               {:status, 206},
               {:headers, [{"x-request-id", "first"}]},
               {:data, <<0, 255>>},
               {:data, "end"},
               {:done, :ok}
             ]
    end

    test "legacy requests resolve a missing provider and preserve qualified model names" do
      for {domain, provider} <- [
            {"api.anthropic.com", :anthropic},
            {"api.openai.com", :openai},
            {"generativelanguage.googleapis.com", :google},
            {"api.groq.com", :groq},
            {"openrouter.ai", :openrouter},
            {"api.x.ai", :xai},
            {"example.invalid", :unknown}
          ] do
        request = %{
          "url" => "https://#{domain}/v1",
          "canonical_json" => ~s({"model":"custom:model"})
        }

        transcript = Transcript.from_map(%{"request" => request, "response" => %{"body" => "ok"}})
        assert transcript.provider == provider
        assert transcript.model_spec == "custom:model"
        assert Transcript.joined_data(transcript) == "ok"
      end
    end

    test "a missing request model falls back to the fixture directory, then unknown" do
      fixture = %{"request" => %{"canonical_json" => "{"}, "response" => %{}}
      transcript = Transcript.from_map(fixture, "fixtures/google/local_model/basic.json")
      assert transcript.model_spec == "google:local-model"
      assert Transcript.from_map(fixture).model_spec == "unknown:unknown"
      assert Transcript.joined_data(transcript) == ""
    end

    test "structured and serialized request bodies redact the same keys in both saved copies" do
      body = %{
        "options" => [%{"apiKey" => "key-marker", "access_token" => "token-marker"}],
        "max_tokens" => 42
      }

      for canonical <- [body, Jason.encode!(body)] do
        request = %{
          "headers" => %{"Authorization" => "header-marker"},
          "canonical_json" => canonical,
          "method" => "POST",
          "url" => "https://example.invalid/v1"
        }

        stored = Transcript.to_map(%{valid_transcript() | request: request})["request"]
        decoded = stored["body"]["b64"] |> Base.decode64!() |> Jason.decode!()
        assert decoded == stored["canonical_json"]
        assert decoded["max_tokens"] == 42

        for marker <- ["key-marker", "token-marker", "header-marker"] do
          refute Jason.encode!(stored) =~ marker
        end
      end
    end

    test "a clean serialized request keeps the original bytes for exact comparisons" do
      body = ~s({ "model" : "test", "max_tokens" : 12 })
      original = valid_transcript()

      stored =
        original |> put_in([Access.key(:request), :canonical_json], body) |> Transcript.to_map()

      assert Base.decode64!(stored["request"]["body"]["b64"]) == body
      assert stored["request"]["canonical_json"] == Jason.decode!(body)
    end
  end

  defp valid_transcript do
    Transcript.new(
      provider: :anthropic,
      model_spec: "anthropic:claude-3-haiku-20240307",
      captured_at: DateTime.utc_now(),
      request: %{
        method: "POST",
        url: "https://api.anthropic.com/v1/messages",
        headers: [{"content-type", "application/json"}],
        canonical_json: %{"model" => "claude-3-haiku-20240307"}
      },
      response_meta: %{
        status: 200,
        headers: [{"content-type", "application/json"}]
      },
      events: [
        {:status, 200},
        {:headers, [{"content-type", "application/json"}]},
        {:data, ~s({"content":"Hello"})},
        {:done, :ok}
      ]
    )
  end
end
