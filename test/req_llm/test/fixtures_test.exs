defmodule ReqLLM.Test.FixturesTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.{Env, FixturePath, Fixtures}

  setup do
    Env.isolate!(~w(REQ_LLM_FIXTURES_MODE REQ_LLM_FIXTURE_REPLAY_ROOT))
    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
  end

  @tag :tmp_dir
  test "a replay root never falls back to the repository for missing files", %{tmp_dir: root} do
    model = ReqLLM.model!(%{provider: :inference, id: "gpt-5-nano"})
    relative = "inference/gpt_5_nano/basic.json"
    original = Path.expand(relative, "test/support/fixtures")
    alternate = Path.join(root, relative)

    assert Fixtures.replay_path(model, []) == :no_fixture
    assert Fixtures.replay_path(model, fixture: "basic") == {:fixture, original}

    System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", root)
    error = assert_raise RuntimeError, fn -> Fixtures.replay_path(model, fixture: "basic") end
    assert error.message =~ "Fixture not found: #{alternate}"

    File.mkdir_p!(Path.dirname(alternate))
    File.cp!(original, alternate)
    assert Fixtures.replay_path(model, fixture: "basic") == {:fixture, alternate}
  end

  test "the configured sample models have distinct provider and model directories" do
    paths =
      ReqLLM.Compatibility.ScenarioCatalog.operations()
      |> Enum.flat_map(fn operation ->
        key = ReqLLM.Operation.Descriptor.config_key(operation.id)
        Application.get_env(:req_llm, key, [])
      end)
      |> Enum.uniq()
      |> Enum.group_by(fn spec ->
        [provider, model] = String.split(spec, ":", parts: 2)
        {provider, FixturePath.slug(model)}
      end)

    assert Enum.filter(paths, fn {_dir, models} -> length(models) > 1 end) == []
  end
end
