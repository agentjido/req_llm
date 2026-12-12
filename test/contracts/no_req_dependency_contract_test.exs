defmodule ReqLLM.NoReqDependencyContractTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  test "application spec does not declare :req as a runtime or included dependency" do
    applications = Application.spec(:req_llm, :applications) || []
    included = Application.spec(:req_llm, :included_applications) || []

    assert :llm_db in applications
    refute :req in applications
    refute :req in included
  end

  test "compiled :req_llm BEAM modules have zero Req or removed Step/Transport references" do
    modules = Application.spec(:req_llm, :modules) || []
    assert modules != []

    forbidden_modules = Enum.filter(modules, &forbidden_module?/1)
    assert forbidden_modules == []

    ebin = Application.app_dir(:req_llm, "ebin")

    violations =
      Enum.flat_map(modules, fn mod ->
        path = Path.join(ebin, "#{mod}.beam") |> String.to_charlist()
        {:ok, {^mod, chunks}} = :beam_lib.chunks(path, [:imports, :atoms])

        imports =
          chunks
          |> Keyword.fetch!(:imports)
          |> Enum.map(fn {imported_mod, _fun, _arity} -> imported_mod end)

        atoms =
          chunks
          |> Keyword.fetch!(:atoms)
          |> Enum.map(fn
            {_index, atom} -> atom
            atom when is_atom(atom) -> atom
          end)

        bad_refs =
          (imports ++ atoms)
          |> Enum.uniq()
          |> Enum.filter(&forbidden_module?/1)

        if bad_refs == [], do: [], else: [{mod, bad_refs}]
      end)

    assert violations == [],
           "Found forbidden Req/Step/Transport BEAM references: #{inspect(violations)}"
  end

  defp forbidden_module?(atom) when is_atom(atom) do
    case Atom.to_string(atom) do
      "Elixir.Req" -> true
      "Elixir.Req." <> _rest -> true
      "Elixir.ReqLLM.Step." <> _rest -> true
      "Elixir.ReqLLM.Transport" -> true
      "Elixir.ReqLLM.Transport." <> _rest -> true
      "Elixir.AWSAuth.Req" -> true
      "Elixir.AWSAuth.Req." <> _rest -> true
      _other -> false
    end
  end
end
