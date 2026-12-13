Code.require_file("../../test/support/v1_api.ex", __DIR__)
ExUnit.start()

defmodule V1ReleaseAPITest do
  use ExUnit.Case

  alias ReqLLM.TestSupport.V1API

  setup_all do
    [reference, candidate, report] = System.argv()
    v1 = reference |> V1API.inventory() |> V1API.public()
    v2 = V1API.packaged_inventory(candidate)

    assert map_size(v2) > 0,
           "No package declarations. Check the extracted source and build paths."

    assert File.read!(Path.join(reference, "priv/deprecations.json")) ==
             File.read!(Path.join(candidate, "pkg/priv/deprecations.json"))

    exceptions = Map.new(V1API.exceptions())
    {:ok, v1: v1, v2: v2, exceptions: exceptions, report: report}
  end

  test "the exceptions match exactly the deprecated V1.32.0 exports", ctx do
    assert map_size(ctx.v1) == 1975
    assert V1API.baseline() == ctx.v1
    deprecated = for {key, :deprecated} <- ctx.v1, do: key
    assert length(deprecated) == 25
    assert Enum.sort(deprecated) == Enum.sort(Map.keys(ctx.exceptions))
  end

  test "the fast application test covers all public V1 functions in its modules", ctx do
    protected = V1API.applications()
    modules = MapSet.new(protected, &elem(&1, 0))
    expected = for {{module, :function, _} = key, :public} <- ctx.v1, module in modules, do: key
    assert V1API.facade(ctx.v2) == V1API.application_facade()
    assert length(expected) == 399
    assert Enum.sort(protected) == Enum.sort(expected)
  end

  test "the package has exactly the reviewed provider, transport and tooling changes", ctx do
    differences = V1API.differences(ctx.v1, ctx.v2, ctx.exceptions)

    lines =
      for {issue, {module, kind, name}} <- differences,
          do: "#{issue}\t#{kind}\t#{module}.#{name}\n"

    File.write!(ctx.report, ["change\tkind\tsignature\n" | lines])

    IO.puts(
      "Compared #{map_size(ctx.v1)} V1 declarations with #{map_size(V1API.public(ctx.v2))} V2 declarations."
    )

    differences
    |> Enum.frequencies_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.each(fn {reason, count} -> IO.puts("#{reason} — #{count}") end)

    errors = V1API.release_errors(differences)
    IO.puts("#{length(errors)} unexpected or stale entries. Full report in #{ctx.report}.")
    assert errors == []

    if System.get_env("REQ_LLM_STRICT_V1") == "1", do: assert(differences == [])
  end
end
