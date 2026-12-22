defmodule ReqLLM.Compatibility.ScenarioCatalogTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Compatibility.ScenarioCatalog

  @operations [
    %{id: :text, test_file: "comprehensive_test.exs"},
    %{id: :embedding, test_file: "embedding_test.exs"},
    %{id: :image, test_file: "image_generation_test.exs"},
    %{id: :speech, test_file: "speech_test.exs"},
    %{id: :transcription, test_file: "transcription_test.exs"},
    %{id: :rerank, test_file: "rerank_test.exs"},
    %{id: :ocr, test_file: "ocr_test.exs"},
    %{id: :video, test_file: "video_generation_test.exs"},
    %{id: :evaluate, test_file: "evaluation_test.exs"},
    %{id: :all, test_file: :provider_directory}
  ]

  @capability_scenarios %{
    "astra" =>
      ~w(astra_async_tools astra_async_streaming astra_reasoning_update astra_steering astra_steering_pending),
    "core" => ~w(basic usage token_limit),
    "conversation" => ~w(context_append),
    "streaming" => ~w(streaming),
    "tools" => ~w(tool_none tool_multi tool_round_trip tool_search),
    "prompt_cache" => ~w(sequential_tool_cache),
    "objects" => ~w(object_basic object_streaming),
    "reasoning" => ~w(reasoning reasoning_summary reasoning_context),
    "embedding" => ~w(embed_basic embed_usage embed_batch),
    "image" => ~w(image_basic image_streaming image_transparent_background),
    "speech" => ~w(speech_basic),
    "transcription" => ~w(transcription_basic),
    "rerank" => ~w(rerank_basic),
    "ocr" => ~w(ocr_basic),
    "video" => ~w(video_basic),
    "evaluate" => ~w(evaluate_basic evaluate_negative evaluate_mixed evaluate_image),
    "grounding" => ~w(grounding_basic grounding_with_context grounding_streaming),
    "grounding_legacy" => ~w(grounding_legacy),
    "multimodal_tool_result" => ~w(multimodal_tool_result),
    "web_search" => ~w(web_search_basic web_search_streaming x_search_streaming),
    "web_fetch" => ~w(web_fetch_basic),
    "logprobs" => ~w(logprobs_non_streaming),
    "request_metadata" => ~w(labels_basic),
    "tool_id_compat" =>
      ~w(tool_id_compat_openai_passthrough tool_id_compat_openai_to_anthropic tool_id_compat_turn_boundary),
    "streaming_structured_output" =>
      ~w(object_streaming_json_schema object_streaming_tool_strict object_streaming_auto streaming_error_handling),
    "azure_streaming_structured_output" =>
      ~w(object_streaming_claude_tool object_streaming_claude_auto),
    "compaction" => ~w(compaction_manual compaction_previous_response compaction_server_side),
    "interactions" => ~w(interactions_basic interactions_streaming interactions_xhigh)
  }

  describe "catalog" do
    test "test tags use CLI-filterable scenario IDs" do
      assert ReqLLM.Test.CompatibilityScenario.tag!(:basic) == [scenario: "basic"]
    end

    test "represents every scenario once" do
      scenario_ids = Enum.map(ScenarioCatalog.scenarios(), & &1.id)

      expected = @capability_scenarios |> Map.values() |> List.flatten()
      assert Enum.sort(scenario_ids) == Enum.sort(expected)
      assert length(scenario_ids) == MapSet.size(MapSet.new(scenario_ids))
    end

    test "exposes exact fixture contracts and applicability metadata" do
      assert ScenarioCatalog.fixtures(:context_append) == [
               "context_append_1",
               "context_append_2"
             ]

      assert ScenarioCatalog.baseline_scenarios(:evaluate) == ["evaluate_basic"]
      assert ScenarioCatalog.baseline_scenarios(:video) == ["video_basic"]
      assert ScenarioCatalog.fixture!(:embed_usage) == "embed_basic"
      assert ScenarioCatalog.fixture!(:multimodal_tool_result, 1) == "multimodal_tool_result_2"

      assert ScenarioCatalog.fixtures(:sequential_tool_cache) == [
               "sequential_tool_cache_1",
               "sequential_tool_cache_2",
               "sequential_tool_cache_3",
               "sequential_tool_cache_4"
             ]

      assert %{
               operation: :text,
               requirements: [:tool_calling],
               applicability: :model_features,
               proof: :fixture_replay
             } = ScenarioCatalog.fetch_scenario!(:tool_multi)

      assert %{
               input_modalities: [:audio],
               output_modalities: [:text],
               providers: :all
             } = ScenarioCatalog.fetch_scenario!(:transcription_basic)
    end

    test "represents every canonical operation and its established route" do
      assert ScenarioCatalog.operations() == @operations

      assert ScenarioCatalog.operation_test_file(:openai, :text) ==
               "test/coverage/openai/comprehensive_test.exs"

      assert ScenarioCatalog.operation_test_file(:google, :all) == "test/coverage/google"
    end

    test "routes providers whose suites live outside the default layout" do
      assert ScenarioCatalog.operation_test_file(:google_vertex, :text) ==
               "test/coverage/google_vertex_gemini/comprehensive_test.exs"

      assert ScenarioCatalog.operation_test_file(:google_vertex, :embedding) ==
               "test/coverage/google_vertex_gemini/embedding_test.exs"

      assert ScenarioCatalog.operation_test_file(:google_vertex, :all) ==
               "test/coverage/google_vertex_gemini"

      for operation <- [:text, :speech, :transcription] do
        assert ScenarioCatalog.operation_test_file(:stepfun_ai, operation) ==
                 "test/coverage/stepfun_ai/api_test.exs"
      end

      for route <- ScenarioCatalog.operation_routes() do
        assert File.exists?(route.test_file),
               "missing operation coverage route for #{route.provider}: #{route.test_file}"
      end
    end

    test "text fixtures of registered providers route to an existing suite" do
      fixture_root = Path.expand("../../support/fixtures", __DIR__)

      providers =
        fixture_root
        |> Path.join("*/*/{basic,labels_basic}.json")
        |> Path.wildcard()
        |> Enum.map(&(&1 |> Path.dirname() |> Path.dirname() |> Path.basename()))
        |> Enum.uniq()
        |> Enum.map(&String.to_atom/1)
        |> Enum.filter(&match?({:ok, _}, ReqLLM.Providers.get(&1)))

      assert :google_vertex in providers

      for provider <- providers do
        test_file = ScenarioCatalog.operation_test_file(provider, :text)

        assert File.exists?(test_file),
               "missing text coverage suite for #{provider}: #{test_file}"
      end
    end

    test "preserves capability selection order and operation metadata" do
      actual =
        Map.new(ScenarioCatalog.capabilities(), fn capability ->
          {:ok, scenarios} = ScenarioCatalog.scenarios_for_capability(capability.id)
          {capability.id, scenarios}
        end)

      assert actual == @capability_scenarios

      assert %{operation: :embedding} =
               Enum.find(ScenarioCatalog.capabilities(), &(&1.id == "embedding"))
    end

    test "limits per-model capability scenarios to applicable providers and proof" do
      assert ScenarioCatalog.model_compat_scenarios_for_capability("web_fetch", :anthropic) ==
               {:ok, ["web_fetch_basic"]}

      assert ScenarioCatalog.model_compat_scenarios_for_capability("web_fetch", :openai) ==
               {:ok, []}

      assert ScenarioCatalog.model_compat_scenarios_for_capability("tool_id_compat", :openai) ==
               {:ok, []}

      assert ScenarioCatalog.model_compat_scenarios_for_capability(
               "tool_id_compat",
               :anthropic
             ) == {:ok, []}
    end

    test "preserves provider-specific routes" do
      assert ScenarioCatalog.scenario_test_file(:google, "grounding_basic") ==
               "test/coverage/google/grounding_test.exs"

      assert ScenarioCatalog.scenario_test_file(:google, :interactions_basic) ==
               "test/coverage/google/interactions_test.exs"

      assert ScenarioCatalog.scenario_test_file(:xai, :object_streaming_auto) ==
               "test/coverage/xai/streaming_structured_output_test.exs"

      assert ScenarioCatalog.scenario_test_file(:google, "basic") == nil

      assert ScenarioCatalog.scenario_test_file(:openai, :logprobs_non_streaming) ==
               "test/coverage/openai/logprobs_test.exs"

      assert ScenarioCatalog.scenario_test_file(:azure, :object_streaming_claude_auto) ==
               "test/coverage/azure/streaming_structured_output_test.exs"

      assert ScenarioCatalog.scenario_test_file(:anthropic, :sequential_tool_cache) ==
               "test/coverage/anthropic/sequential_tool_cache_test.exs"

      assert ScenarioCatalog.scenario_test_file(:openai, :sequential_tool_cache) ==
               "test/coverage/openai/sequential_tool_cache_test.exs"

      assert ScenarioCatalog.scenario_test_file(:zai_coding_plan, :sequential_tool_cache) ==
               "test/coverage/zai_coding_plan/sequential_tool_cache_test.exs"
    end

    test "fixture-backed contracts have evidence and focused routes exist" do
      fixture_root = Path.expand("../../support/fixtures", __DIR__)

      fixture_files =
        (Path.wildcard(Path.join(fixture_root, "*/*.json")) ++
           Path.wildcard(Path.join(fixture_root, "*/*/*.json")))
        |> Enum.map(&Path.basename(&1, ".json"))
        |> MapSet.new()

      for scenario <- ScenarioCatalog.scenarios(),
          scenario.proof == :fixture_replay,
          fixture <- scenario.fixtures do
        assert MapSet.member?(fixture_files, fixture),
               "missing fixture evidence for scenario #{scenario.id} fixture #{fixture}"
      end

      for route <- ScenarioCatalog.routes() do
        assert File.exists?(route.test_file),
               "missing focused coverage route for scenario #{route.scenario}: #{route.test_file}"
      end
    end

    test "every current coverage scenario tag resolves through the catalog" do
      sources =
        Path.wildcard("test/coverage/*.exs") ++
          Path.wildcard("test/coverage/*/*.exs") ++
          Path.wildcard("test/support/provider_test/*.ex")

      source = Enum.map_join(sources, "\n", &File.read!/1)
      refute source =~ "@tag scenario:"

      tagged_ids =
        ~r/CompatibilityScenario\.tag!\(:(?<id>[a-z0-9_]+)\)/
        |> Regex.scan(source, capture: :all_names)
        |> List.flatten()
        |> MapSet.new()

      catalog_ids = ScenarioCatalog.scenarios() |> Enum.map(& &1.id) |> MapSet.new()

      assert tagged_ids == catalog_ids
    end
  end

  describe "validation" do
    test "rejects duplicate scenario IDs" do
      capabilities = [%{id: "core", operation: :text}]
      scenarios = [scenario("basic"), scenario("basic")]

      assert_raise ArgumentError, ~r/duplicate scenario IDs/, fn ->
        ScenarioCatalog.validate!(@operations, capabilities, scenarios, [])
      end
    end

    test "rejects unknown capabilities" do
      capabilities = [%{id: "core", operation: :text}]
      scenarios = [scenario("basic", capability: "missing")]

      assert_raise ArgumentError, ~r/references unknown capability/, fn ->
        ScenarioCatalog.validate!(@operations, capabilities, scenarios, [])
      end
    end

    test "rejects invalid routes" do
      capabilities = [%{id: "core", operation: :text}]
      scenarios = [scenario("basic")]
      routes = [%{provider: :openai, scenario: "unknown", test_file: "test/coverage/openai.exs"}]

      assert_raise ArgumentError, ~r/invalid scenario route/, fn ->
        ScenarioCatalog.validate!(@operations, capabilities, scenarios, routes)
      end
    end

    test "identifies missing fixture contracts and unknown requirement tags" do
      capabilities = [%{id: "core", operation: :text}]

      assert_raise ArgumentError, ~r/scenario "basic" is missing its fixture contract/, fn ->
        ScenarioCatalog.validate!(
          @operations,
          capabilities,
          [scenario("basic", fixtures: [])],
          []
        )
      end

      assert_raise ArgumentError,
                   ~r/scenario "basic" has invalid requirements: \[:unknown\]/,
                   fn ->
                     ScenarioCatalog.validate!(
                       @operations,
                       capabilities,
                       [scenario("basic", requirements: [:unknown])],
                       []
                     )
                   end
    end
  end

  describe "validation of catalog structure" do
    test "rejects entries with missing or unknown fields" do
      missing = Map.delete(scenario("basic"), :providers)
      unknown = Map.put(scenario("basic"), :notes, "extra")

      assert_raise ArgumentError, ~s(scenario "basic" missing fields: [:providers]), fn ->
        ScenarioCatalog.validate!(@operations, [core_capability()], [missing], [])
      end

      assert_raise ArgumentError, ~s(scenario "basic" has unknown fields: [:notes]), fn ->
        ScenarioCatalog.validate!(@operations, [core_capability()], [unknown], [])
      end
    end

    test "requires operations to match ReqLLM.ModelOperation and route to test files" do
      assert_raise ArgumentError, ~r/catalog operations must match ReqLLM.ModelOperation/, fn ->
        ScenarioCatalog.validate!(Enum.drop(@operations, -1), [], [], [])
      end

      operations = List.replace_at(@operations, 0, %{id: :text, test_file: "comprehensive.exs"})

      assert_raise ArgumentError, ~r/invalid operation route: %\{.*comprehensive\.exs/, fn ->
        ScenarioCatalog.validate!(operations, [], [], [])
      end
    end

    test "rejects capabilities with a blank ID or an unknown operation" do
      for capability <- [%{id: "", operation: :text}, %{id: "chat", operation: :chat}] do
        assert_raise ArgumentError, ~r/invalid capability/, fn ->
          ScenarioCatalog.validate!(@operations, [capability], [], [])
        end
      end
    end
  end

  describe "validation of scenario fields" do
    test "requires the scenario operation to match its capability" do
      assert_invalid_scenario(
        scenario("basic", operation: :embedding),
        ~s(scenario "basic" has incompatible operation :embedding)
      )
    end

    test "rejects empty or duplicated modality and transport lists" do
      assert_invalid_scenario(
        scenario("basic", input_modalities: []),
        ~s(scenario "basic" has invalid input_modalities: [])
      )

      assert_invalid_scenario(
        scenario("basic", transports: [:websocket, :websocket]),
        ~s(scenario "basic" has invalid transports: [:websocket, :websocket])
      )
    end

    test "rejects unknown proof and applicability values" do
      assert_invalid_scenario(
        scenario("basic", proof: :anecdotal),
        ~s(scenario "basic" has invalid proof: :anecdotal)
      )

      assert_invalid_scenario(
        scenario("basic", applicability: :everywhere),
        ~s(scenario "basic" has invalid applicability: :everywhere)
      )
    end

    test "rejects fixture names that are paths or duplicates" do
      assert_invalid_scenario(
        scenario("basic", fixtures: ["openai/basic"]),
        ~s(scenario "basic" has invalid fixtures: ["openai/basic"])
      )

      assert_invalid_scenario(
        scenario("basic", fixtures: ["basic", "basic"]),
        ~s(scenario "basic" has invalid fixtures: ["basic", "basic"])
      )
    end

    test "requires a non-empty list of unique provider atoms" do
      for providers <- [[], ["openai"], [:openai, :openai]] do
        assert_invalid_scenario(
          scenario("basic", providers: providers),
          ~s(scenario "basic" has invalid providers: #{inspect(providers)})
        )
      end
    end

    test "requires model-feature scenarios to declare requirements" do
      assert_invalid_scenario(
        scenario("basic", applicability: :model_features),
        ~s(scenario "basic" is missing model-feature requirements)
      )
    end
  end

  describe "validation of routes" do
    test "accepts routes only for providers the scenario applies to" do
      scenarios = [scenario("basic", providers: [:openai])]
      route = %{provider: :openai, scenario: "basic", test_file: "test/coverage/openai_test.exs"}

      assert :ok =
               ScenarioCatalog.validate!(@operations, [core_capability()], scenarios, [route])

      assert_raise ArgumentError, ~r/invalid scenario route/, fn ->
        ScenarioCatalog.validate!(@operations, [core_capability()], scenarios, [
          %{route | provider: :anthropic}
        ])
      end
    end

    test "rejects duplicate provider and scenario routes" do
      route = %{provider: :openai, scenario: "basic", test_file: "test/coverage/openai_test.exs"}

      assert_raise ArgumentError, ~s(duplicate scenario routes: [openai: "basic"]), fn ->
        ScenarioCatalog.validate!(@operations, [core_capability()], [scenario("basic")], [
          route,
          %{route | test_file: "test/coverage/other_test.exs"}
        ])
      end
    end
  end

  describe "lookup errors" do
    test "fetch_scenario!/1 and fixture!/2 raise for unknown scenarios and indexes" do
      assert_raise ArgumentError, ~s(unknown compatibility scenario: "teleport"), fn ->
        ScenarioCatalog.fetch_scenario!("teleport")
      end

      fixture_count = length(ScenarioCatalog.fixtures("basic"))

      assert_raise ArgumentError,
                   ~s(scenario "basic" has no fixture at index #{fixture_count}),
                   fn -> ScenarioCatalog.fixture!("basic", fixture_count) end
    end

    test "falls back to the operation test file without a scenario and rejects unknown operations" do
      assert ScenarioCatalog.scenario_test_file(:openai, nil) == nil

      assert ScenarioCatalog.test_file(:openai, :embedding) ==
               ScenarioCatalog.operation_test_file(:openai, :embedding)

      assert_raise ArgumentError, "unknown compatibility operation: :teleport", fn ->
        ScenarioCatalog.operation_test_file(:openai, :teleport)
      end
    end
  end

  defp assert_invalid_scenario(scenario, message) do
    assert_raise ArgumentError, message, fn ->
      ScenarioCatalog.validate!(@operations, [core_capability()], [scenario], [])
    end
  end

  defp core_capability, do: %{id: "core", operation: :text}

  defp scenario(id, overrides \\ []) do
    Map.merge(
      %{
        id: id,
        capability: "core",
        operation: :text,
        input_modalities: [:text],
        output_modalities: [:text],
        requirements: [],
        transports: [:request_response],
        fixtures: [id],
        proof: :fixture_replay,
        applicability: :operation,
        providers: :all
      },
      Map.new(overrides)
    )
  end
end
