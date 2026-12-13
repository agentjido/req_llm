defmodule ReqLLM.TestSupport.V1API do
  @moduledoc false

  @contracts Path.expand("../contracts", __DIR__)

  def applications do
    for line <- lines("v1_application_api.txt"),
        [module | names] = String.split(line),
        name <- names,
        do: {module, :function, name}
  end

  def exceptions do
    Enum.map(lines("v1_deprecated.txt"), fn line ->
      [old, replacement] = String.split(line)
      {key(old), key(replacement)}
    end)
  end

  def baseline do
    extensions =
      for line <- lines("v1_extensions.txt"),
          [status, kind, module | names] = String.split(line),
          name <- names,
          do: {{module, String.to_existing_atom(kind), name}, String.to_existing_atom(status)}

    Map.new(extensions)
    |> Map.merge(Map.new(applications(), &{&1, :public}))
    |> Map.merge(Map.new(exceptions(), fn {key, _} -> {key, :deprecated} end))
  end

  def facade(inventory) do
    for {{"ReqLLM", :function, _} = key, status} <- inventory,
        status != :hidden,
        into: MapSet.new(),
        do: key
  end

  def application_facade do
    applications() |> Enum.filter(&(elem(&1, 0) == "ReqLLM")) |> MapSet.new()
  end

  def transport_changes do
    for line <- lines("v1_transport.txt"),
        [_group, change, kind, module | names] = String.split(line),
        name <- names,
        do: {String.to_existing_atom(change), {module, String.to_existing_atom(kind), name}}
  end

  def tooling_removals do
    [
      {:missing, {"Mix.Tasks.ReqLlm.Install", :task, "run/1"}},
      {:missing, {"Mix.Tasks.ReqLlm.MigrationAudit", :task, "run/1"}},
      {:missing, {"ReqLLM.Migration", :type, "report/0"}}
      | for(
          name <- ~w(audit/0 audit/1 audit/2 exit_status/1 format_human/1),
          do: {:missing, {"ReqLLM.Migration", :function, name}}
        )
    ]
  end

  def release_errors(differences) do
    expected = transport_changes() ++ tooling_removals()

    Enum.map(differences -- expected, &{:unexpected, &1}) ++
      Enum.map(expected -- differences, &{:stale, &1})
  end

  defp lines(file) do
    @contracts |> Path.join(file) |> File.read!() |> String.split("\n", trim: true)
  end

  defp key(signature) do
    {name, module} = signature |> String.split(".") |> List.pop_at(-1)
    {Enum.join(module, "."), :function, name}
  end

  def inventory(root),
    do: inventory(Path.join(root, "_build/test/lib/req_llm/ebin"), root, ["lib/"])

  def checkout_inventory do
    inventory(Application.app_dir(:req_llm, "ebin"), Path.expand("../..", __DIR__), [
      "lib/",
      "maintainer/lib/"
    ])
  end

  def packaged_inventory(app) do
    inventory(Path.join(app, "_build/prod/lib/req_llm/ebin"), Path.join(app, "pkg"), [
      "lib/",
      "maintainer/lib/"
    ])
  end

  defp inventory(ebin, root, sources) do
    ebin
    |> Path.join("Elixir.*.beam")
    |> Path.wildcard()
    |> Enum.flat_map(&declarations(&1, root, sources))
    |> Map.new()
  end

  def application_inventory(keys) do
    ebin = Application.app_dir(:req_llm, "ebin")

    root =
      ReqLLM.module_info(:compile)[:source]
      |> List.to_string()
      |> Path.dirname()
      |> Path.dirname()

    keys
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.map(&Path.join(ebin, "Elixir.#{&1}.beam"))
    |> Enum.filter(&File.regular?/1)
    |> Enum.flat_map(&declarations(&1, root))
    |> Map.new()
  end

  defp declarations(path, root, sources \\ ["lib/"]) do
    file = String.to_charlist(path)
    {:ok, {module, chunks}} = :beam_lib.chunks(file, [:compile_info, :exports])
    source = chunks[:compile_info][:source] |> List.to_string() |> Path.relative_to(root)

    if String.starts_with?(source, sources) and File.regular?(Path.join(root, source)) do
      {:docs_v1, _, _, _, doc, _, entries} = Code.fetch_docs(path)
      members(inspect(module), doc, entries, chunks[:exports], file)
    else
      []
    end
  end

  defp members("Mix.Tasks." <> _, :hidden, _, _, _), do: []

  defp members("Mix.Tasks." <> _ = module, _, _, exports, _) do
    if {:run, 1} in exports, do: [{{module, :task, "run/1"}, :public}], else: []
  end

  defp members(module, module_doc, entries, exports, file) do
    optional = optional_callbacks(file, exports)

    for {{kind, name, arity}, _, _, doc, meta} <- entries,
        kind in [:function, :macro, :callback, :macrocallback, :type],
        n <- (arity - Map.get(meta, :defaults, 0))..arity,
        exported?(exports, kind, name, n) do
      status =
        cond do
          module_doc == :hidden or doc == :hidden -> :hidden
          Map.has_key?(meta, :deprecated) -> :deprecated
          kind in [:callback, :macrocallback] and {name, n} in optional -> :optional
          kind in [:callback, :macrocallback] -> :required
          true -> :public
        end

      {{module, kind, "#{name}/#{n}"}, status}
    end
  end

  def public(inventory), do: Map.reject(inventory, fn {_, status} -> status == :hidden end)

  defp exported?(exports, :function, name, n), do: {name, n} in exports
  defp exported?(exports, :macro, name, n), do: {:"MACRO-#{name}", n + 1} in exports
  defp exported?(_, _, _, _), do: true

  defp optional_callbacks(file, exports) do
    if {:behaviour_info, 1} in exports do
      {:ok, {_, [abstract_code: {:raw_abstract_v1, forms}]}} =
        :beam_lib.chunks(file, [:abstract_code])

      for {:attribute, _, :optional_callbacks, list} <- forms, callback <- list, do: callback
    else
      []
    end
  end

  def differences(v1, v2, exceptions) do
    modules = MapSet.new(Map.keys(v1), &elem(&1, 0))

    missing =
      for {key, status} <- v1,
          Map.get(v2, key) in [nil, :hidden],
          status != :deprecated or not Map.has_key?(exceptions, key),
          do: {Map.get(v2, key, :missing), key}

    required =
      for {{module, _, _} = key, :required} <- v2,
          module in modules,
          Map.get(v1, key) != :required,
          do: {:required, key}

    replacements =
      for {_, key} <- exceptions, Map.get(v2, key) != :public, do: {:replacement, key}

    Enum.sort(Enum.uniq(missing ++ required ++ replacements))
  end
end
