defmodule ReqLLM.Test.ModelMatrixTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Test.{FakeRegistry, ModelMatrix}

  @opts [registry: FakeRegistry]

  test "Google discovery excludes historical text models and keeps exact replay available" do
    historical =
      ~w(google:gemini-2.0-flash google:gemini-2.0-flash-exp google:gemini-2.0-flash-lite
                    google:gemini-2.5-flash google:gemini-2.5-pro)

    google = fn pattern ->
      ModelMatrix.models_for_provider(:google, env: %{"REQ_LLM_MODELS" => pattern})
    end

    discovered = google.("google:*")
    assert "google:gemini-2.5-flash-lite" in discovered
    assert "google:gemini-pro-latest" in discovered
    assert Enum.all?(historical, &(&1 not in discovered))
    assert google.(Enum.join(historical, ",")) == Enum.sort(historical)

    assert google.("google:*,google:gemini-2.5-pro") ==
             Enum.sort(["google:gemini-2.5-pro" | discovered])
  end

  describe "selected_specs/0 with defaults" do
    test "returns the representative text models in sorted order" do
      assert ModelMatrix.selected_specs() == ~w(
        amazon_bedrock:cohere.command-r-plus-v1:0
        anthropic:claude-haiku-4-5-20251001
        azure:claude-haiku-4-5
        google:gemini-3.5-flash-lite
        llmapi:gpt-4o-mini
        openai:chat-latest
        openai:gpt-6-luna
      )
    end

    test "keeps focused scenarios distinct from the full text suite" do
      alias ReqLLM.ProviderTest.Comprehensive

      assert Comprehensive.sample?("openai:gpt-6-luna", :tool_round_trip)
      assert Comprehensive.sample?("azure:claude-haiku-4-5", :object_streaming)
      refute Comprehensive.sample?("azure:claude-haiku-4-5", :basic)
      refute Comprehensive.sample?("llmapi:gpt-4o-mini", :tool_round_trip)
    end
  end

  describe "selected_specs/0 with REQ_LLM_MODELS=all" do
    test "filtering historical models precedes sampling" do
      for pattern <- ["all", "*:*", "google:*"] do
        env = %{"REQ_LLM_MODELS" => pattern, "REQ_LLM_SAMPLE" => "1"}

        assert ModelMatrix.models_for_provider(:google, [env: env] ++ @opts) ==
                 ["google:gemini-3-flash-preview"]
      end
    end

    test "returns all available models" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "all"}] ++ @opts)

      assert length(specs) == 10
      assert Enum.any?(specs, &String.starts_with?(&1, "openai:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "anthropic:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "google:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "groq:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "xai:"))
    end

    test "includes models from all providers" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "all"}] ++ @opts)

      assert Enum.count(specs, &String.starts_with?(&1, "anthropic:")) == 2
      assert Enum.count(specs, &String.starts_with?(&1, "openai:")) == 2
      assert Enum.count(specs, &String.starts_with?(&1, "google:")) == 2
      assert Enum.count(specs, &String.starts_with?(&1, "groq:")) == 2
      assert Enum.count(specs, &String.starts_with?(&1, "xai:")) == 2
    end
  end

  describe "selected_specs/0 with pattern matching" do
    test "selects all models from specific provider" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "anthropic:*"}] ++ @opts)

      refute Enum.empty?(specs)
      assert Enum.all?(specs, &String.starts_with?(&1, "anthropic:"))
      assert length(specs) == 2
      assert "anthropic:claude-sonnet-4-5-20250929" in specs
      assert "anthropic:claude-3-5-haiku-20241022" in specs
    end

    test "handles multiple specific models" do
      pattern = "openai:gpt-4o,anthropic:claude-3-5-haiku-20241022"
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => pattern}] ++ @opts)

      assert length(specs) == 2
      assert "openai:gpt-4o" in specs
      assert "anthropic:claude-3-5-haiku-20241022" in specs
    end

    test "handles wildcard patterns mixed with specific" do
      pattern = "anthropic:*,openai:gpt-4o"
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => pattern}] ++ @opts)

      assert Enum.any?(specs, &String.starts_with?(&1, "anthropic:"))
      assert "openai:gpt-4o" in specs
      refute "openai:gpt-4o-mini" in specs
    end

    test "handles *:* wildcard for all models" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "*:*"}] ++ @opts)

      assert length(specs) == 10
      assert Enum.any?(specs, &String.starts_with?(&1, "anthropic:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "openai:"))
    end

    test "handles 'all' keyword" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "all"}] ++ @opts)

      assert length(specs) == 10
    end
  end

  describe "selected_specs/0 with sampling" do
    test "samples specified number per provider" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_SAMPLE" => "1"}
          ] ++ @opts
        )

      assert length(specs) == 5

      providers = specs |> Enum.map(&(String.split(&1, ":") |> hd())) |> Enum.uniq()
      assert length(providers) == 5
    end

    test "sampling preserves provider diversity" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_SAMPLE" => "1"}
          ] ++ @opts
        )

      assert Enum.any?(specs, &String.starts_with?(&1, "anthropic:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "openai:"))
      assert Enum.any?(specs, &String.starts_with?(&1, "google:"))
    end

    test "ignores invalid sample values" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_SAMPLE" => "invalid"}
          ] ++ @opts
        )

      assert length(specs) == 10
    end

    test "ignores negative sample values" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_SAMPLE" => "-1"}
          ] ++ @opts
        )

      assert length(specs) == 10
    end
  end

  describe "selected_specs/0 with exclusions" do
    test "excludes specified models" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_EXCLUDE" => "openai:gpt-4o"}
          ] ++ @opts
        )

      refute "openai:gpt-4o" in specs
      assert "openai:gpt-4o-mini" in specs
    end

    test "handles multiple exclusions with comma" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{
              "REQ_LLM_MODELS" => "all",
              "REQ_LLM_EXCLUDE" => "openai:gpt-4o,anthropic:claude-3-5-haiku-20241022"
            }
          ] ++ @opts
        )

      refute "openai:gpt-4o" in specs
      refute "anthropic:claude-3-5-haiku-20241022" in specs
      assert length(specs) == 8
    end

    test "handles multiple exclusions with space" do
      specs =
        ModelMatrix.selected_specs(
          [
            env: %{
              "REQ_LLM_MODELS" => "all",
              "REQ_LLM_EXCLUDE" => "openai:gpt-4o anthropic:claude-3-5-haiku-20241022"
            }
          ] ++ @opts
        )

      refute "openai:gpt-4o" in specs
      refute "anthropic:claude-3-5-haiku-20241022" in specs
    end
  end

  describe "edge cases" do
    test "handles empty pattern list" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => ""}] ++ @opts)

      assert specs == []
    end

    test "handles invalid provider in pattern" do
      specs =
        ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "nonexistent:*"}] ++ @opts)

      assert specs == []
    end

    test "handles malformed patterns gracefully" do
      specs = ModelMatrix.selected_specs([env: %{"REQ_LLM_MODELS" => "invalid"}] ++ @opts)

      assert specs == []
    end

    test "handles invalid operation filters gracefully" do
      specs =
        ModelMatrix.selected_specs([env: %{"REQ_LLM_OPERATION" => "not-real"}] ++ @opts)

      assert specs == []
    end
  end

  describe "models_for_provider/1" do
    test "video samples use the same selection and exclusions as other operations" do
      assert ModelMatrix.models_for_provider(:minimax, operation: :video) == [
               "minimax:MiniMax-H3"
             ]

      assert ModelMatrix.models_for_provider(:minimax,
               operation: :video,
               env: %{"REQ_LLM_MODELS" => "minimax:*"}
             ) ==
               ~w(minimax:MiniMax-H3 minimax:MiniMax-H3-Highspeed minimax:MiniMax-H3-Lite)

      env = %{
        "REQ_LLM_MODELS" => "minimax:MiniMax-H3,minimax:MiniMax-H3-Lite,elevenlabs:scribe_v2",
        "REQ_LLM_EXCLUDE" => "minimax:MiniMax-H3"
      }

      assert ModelMatrix.selected_specs(operation: :video, env: env) == [
               "minimax:MiniMax-H3-Lite"
             ]

      assert ModelMatrix.selected_specs(operation: :transcription, env: env) == [
               "elevenlabs:scribe_v2"
             ]

      assert ModelMatrix.selected_specs(operation: :text, env: env) == []
    end

    test "filters to specific provider" do
      specs = ModelMatrix.models_for_provider(:anthropic)

      refute Enum.empty?(specs)
      assert Enum.all?(specs, &String.starts_with?(&1, "anthropic:"))
    end

    test "works with wildcard selection" do
      opts = [env: %{"REQ_LLM_MODELS" => "all"}] ++ @opts
      specs = ModelMatrix.models_for_provider(:openai, opts)

      assert length(specs) == 2
      assert "openai:gpt-4o" in specs
      assert "openai:gpt-4o-mini" in specs
    end

    test "returns empty list for provider not in selection" do
      opts = [env: %{"REQ_LLM_MODELS" => "anthropic:*"}] ++ @opts
      specs = ModelMatrix.models_for_provider(:openai, opts)

      assert specs == []
    end

    test "works with sampling" do
      opts = [env: %{"REQ_LLM_MODELS" => "all", "REQ_LLM_SAMPLE" => "1"}] ++ @opts
      specs = ModelMatrix.models_for_provider(:anthropic, opts)

      assert length(specs) == 1
      assert Enum.all?(specs, &String.starts_with?(&1, "anthropic:"))
    end
  end
end
