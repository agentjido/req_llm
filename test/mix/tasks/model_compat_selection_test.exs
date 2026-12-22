defmodule Mix.Tasks.ReqLlm.ModelCompatSelectionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelCompat

  @sample_keys ~w(
    sample_text_models
    sample_embedding_models
    sample_image_models
    sample_speech_models
    sample_transcription_models
    sample_rerank_models
    sample_ocr_models
    sample_video_models
    sample_evaluate_models
  )a

  setup do
    previous = Map.new(@sample_keys, &{&1, Application.fetch_env(:req_llm, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:req_llm, key, value)
        {key, :error} -> Application.delete_env(:req_llm, key)
      end)
    end)
  end

  defp registry(entries) do
    entries
    |> Enum.group_by(&elem(&1, 0), fn {provider, id} -> %{"id" => id, "provider" => provider} end)
  end

  defp fresh_dir! do
    dir = Path.join(System.tmp_dir!(), "model_compat_run_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp listed_ids(output) do
    ~r/^  \e\[[\d;]*m\S+\e\[0m (\S+)/mu
    |> Regex.scan(output)
    |> Enum.map(&List.last/1)
  end

  describe "select_models/3 without a model spec" do
    test "uses the configured sample list of the selected operation" do
      for {type, key, provider, id} <- [
            {"text", :sample_text_models, :openai, "gpt-4o-mini"},
            {"embedding", :sample_embedding_models, :openai, "text-embedding-3-small"},
            {"image", :sample_image_models, :google, "gemini-2.5-flash-image"},
            {"speech", :sample_speech_models, :openai, "tts-1"},
            {"transcription", :sample_transcription_models, :openai, "whisper-1"},
            {"rerank", :sample_rerank_models, :cohere, "rerank-v3.5"},
            {"video", :sample_video_models, :minimax, "MiniMax-H3"},
            {"evaluate", :sample_evaluate_models, :openai, "gpt-6-luna"}
          ] do
        Application.put_env(:req_llm, key, ["#{provider}:#{id}"])

        assert ModelCompat.select_models(registry([{provider, id}]), nil, type: type) == [
                 {provider, id}
               ],
               "expected #{type} to use #{key}"
      end
    end

    test "drops malformed, unimplemented and unregistered sample entries" do
      Application.put_env(:req_llm, :sample_text_models, [
        "openai:gpt-4o-mini",
        "malformed-entry",
        "nosuchprovider:model",
        "openai:not-in-registry",
        "anthropic:claude-haiku-4-5-20251001"
      ])

      registry = registry([{:openai, "gpt-4o-mini"}, {:openai, "not-in-registry-either"}])

      assert ModelCompat.select_models(registry, nil, []) == [{:openai, "gpt-4o-mini"}]
    end

    test "catalog gateway samples are kept for text but dropped for specialty operations" do
      registry = registry([{:llmapi, "gpt-4o-mini"}])
      Application.put_env(:req_llm, :sample_text_models, ["llmapi:gpt-4o-mini"])
      Application.put_env(:req_llm, :sample_ocr_models, ["llmapi:gpt-4o-mini"])

      assert ModelCompat.select_models(registry, nil, []) == [{:llmapi, "gpt-4o-mini"}]
      assert ModelCompat.select_models(registry, nil, type: "ocr") == []
    end

    test "the all operation combines every configured sample list" do
      for key <- @sample_keys, do: Application.put_env(:req_llm, key, [])
      Application.put_env(:req_llm, :sample_text_models, ["openai:gpt-4o-mini"])
      Application.put_env(:req_llm, :sample_speech_models, ["openai:tts-1"])
      Application.put_env(:req_llm, :sample_evaluate_models, ["openai:gpt-6-luna"])

      registry =
        registry([
          {:openai, "gpt-4o-mini"},
          {:openai, "tts-1"},
          {:openai, "gpt-6-luna"},
          {:openai, "whisper-1"}
        ])

      assert ModelCompat.select_models(registry, nil, type: "all") == [
               {:openai, "gpt-4o-mini"},
               {:openai, "gpt-6-luna"},
               {:openai, "tts-1"}
             ]
    end
  end

  describe "select_models/3 with a model spec" do
    test "a prefix spec keeps only registry models that support the selected operation" do
      registry =
        registry([
          {:openai, "gpt-4o-mini"},
          {:openai, "gpt-4o-mini-tts"},
          {:openai, "gpt-4o-transcribe"},
          {:openai, "gpt-4o-unreleased"},
          {:openai, "o3"}
        ])

      assert ModelCompat.select_models(registry, "openai:gpt-4o*", []) == [
               {:openai, "gpt-4o-mini"}
             ]

      assert ModelCompat.select_models(registry, "openai:gpt-4o*", type: "speech") == [
               {:openai, "gpt-4o-mini-tts"}
             ]

      assert ModelCompat.select_models(registry, "openai:gpt-4o*", type: "transcription") == [
               {:openai, "gpt-4o-transcribe"}
             ]
    end

    test "bare provider and all-provider specs select every implemented registry model" do
      registry =
        registry([
          {:openai, "gpt-4o-mini"},
          {:anthropic, "claude-haiku-4-5-20251001"},
          {:nosuchprovider, "model"}
        ])

      assert ModelCompat.select_models(registry, "openai", []) == [{:openai, "gpt-4o-mini"}]

      assert ModelCompat.select_models(registry, "*:*", []) == [
               {:anthropic, "claude-haiku-4-5-20251001"},
               {:openai, "gpt-4o-mini"}
             ]
    end

    test "an alias spec selects the canonical registry model" do
      registry = registry([{:anthropic, "claude-haiku-4-5-20251001"}])

      assert ModelCompat.select_models(registry, "anthropic:claude-haiku-4-5", []) == [
               {:anthropic, "claude-haiku-4-5-20251001"}
             ]
    end

    test "implemented providers absent from the registry select nothing" do
      registry = registry([{:openai, "gpt-4o-mini"}])

      assert ModelCompat.select_models(registry, "anthropic:*", []) == []
      assert ModelCompat.select_models(registry, "anthropic:claude*", []) == []
    end

    test "sampling a spec without a configured list keeps the first active model per provider" do
      Application.put_env(:req_llm, :sample_text_models, [])

      registry =
        registry([
          {:openai, "gpt-4o-mini"},
          {:openai, "gpt-4o"},
          {:google, "gemini-2.5-pro"},
          {:google, "gemini-pro-latest"}
        ])

      assert ModelCompat.select_models(registry, "*:*", sample: true) == [
               {:google, "gemini-pro-latest"},
               {:openai, "gpt-4o"}
             ]

      Application.put_env(:req_llm, :sample_text_models, ["openai:gpt-4o-mini"])

      assert ModelCompat.select_models(registry, "*:*", sample: true) == [
               {:openai, "gpt-4o-mini"}
             ]

      assert ModelCompat.select_models(registry, "*:*", sample: true, type: "all") == [
               {:openai, "gpt-4o-mini"}
             ]
    end
  end

  describe "run/1 selection failures" do
    test "an exact model missing from the registry fails without testing anything" do
      output =
        capture_io(fn ->
          assert_raise Mix.Error, ~s(No models match spec: "openai:not-a-real-model"), fn ->
            ModelCompat.run(["openai:not-a-real-model"])
          end
        end)

      assert output =~ "Model Coverage"
      assert output =~ "Skipping openai:not-a-real-model (not in registry)"
      refute output =~ "Testing "
    end

    test "unknown providers are skipped for provider-wide and bare specs" do
      for spec <- ["nosuchprovider:*", "nosuchprovider"] do
        output =
          capture_io(fn ->
            assert_raise Mix.Error, "No models match spec: #{inspect(spec)}", fn ->
              ModelCompat.run([spec])
            end
          end)

        assert output =~ "Skipping nosuchprovider: provider not implemented"
      end
    end

    test "a capability group that applies to none of the selected models stops the run" do
      Application.put_env(:req_llm, :sample_text_models, ["openai:gpt-4o-mini"])

      capture_io(fn ->
        assert_raise Mix.Error,
                     ~s(No replayable per-model scenarios apply to capability web_fetch: "openai:gpt-4o-mini"),
                     fn ->
                       ModelCompat.run(["openai:gpt-4o-mini", "--capability", "web_fetch"])
                     end
      end)

      output =
        capture_io(fn ->
          assert_raise Mix.Error,
                       "No replayable per-model scenarios apply to capability web_fetch",
                       fn -> ModelCompat.run(["--sample", "--capability", "web_fetch"]) end
        end)

      assert output =~ "Sample Models"
    end

    test "an unknown capability group is rejected for provider-scoped selection" do
      capture_io(fn ->
        assert_raise Mix.Error, "Unknown capability group: nope", fn ->
          ModelCompat.run(["openai:gpt-4o-mini", "--capability", "nope"])
        end
      end)
    end
  end

  describe "run/1 broad replay in a checkout without recordings" do
    test "a prefix spec reports matching models of the selected type as untested" do
      output =
        File.cd!(fresh_dir!(), fn -> capture_io(fn -> ModelCompat.run(["openai:gpt-4o*"]) end) end)

      assert output =~ "Testing 0 model(s) (replay mode)..."
      assert output =~ "Enhanced Coverage Report"
      assert output =~ ~r/Overall Coverage: 0\/\d+ active models passing/
      refute output =~ "PASSING FIXTURES"
      ids = listed_ids(output)
      assert "gpt-4o-mini" in ids
      refute "gpt-4o-transcribe" in ids
      refute "gpt-4o-mini-tts" in ids

      output =
        File.cd!(fresh_dir!(), fn ->
          capture_io(fn -> ModelCompat.run(["openai:gpt-4o*", "--type", "transcription"]) end)
        end)

      ids = listed_ids(output)
      assert "gpt-4o-transcribe" in ids
      refute "gpt-4o-mini" in ids
    end

    test "bare provider and all-provider specs list only models of the selected type" do
      output =
        File.cd!(fresh_dir!(), fn ->
          capture_io(fn -> ModelCompat.run(["openai", "--type", "speech"]) end)
        end)

      ids = listed_ids(output)
      assert "tts-1" in ids
      refute "gpt-4o-mini" in ids

      output =
        File.cd!(fresh_dir!(), fn ->
          capture_io(fn -> ModelCompat.run(["*:*", "--type", "rerank"]) end)
        end)

      assert output =~ "Testing 0 model(s) (replay mode)..."
      assert output =~ "Cohere"
      assert "rerank-v3.5" in listed_ids(output)
      refute "gpt-4o-mini" in listed_ids(output)
    end

    test "a sample replay runs nothing and prints an empty summary" do
      Application.put_env(:req_llm, :sample_text_models, ["openai:gpt-4o-mini"])

      output =
        File.cd!(fresh_dir!(), fn ->
          capture_io(fn -> assert ModelCompat.run(["--sample"]) == :ok end)
        end)

      assert output =~ "Sample Models"
      assert output =~ "Testing 0 model(s) (replay mode)..."
      assert output =~ "Summary"
      refute output =~ "Coverage:"
    end
  end
end
