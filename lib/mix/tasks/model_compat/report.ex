defmodule Mix.Tasks.ReqLlm.ModelCompat.Report do
  @moduledoc false

  alias ReqLLM.Compatibility.{Evidence, ScenarioCatalog}

  @typep statuses :: %{optional(String.t()) => String.t()}
  @typep model_key :: {atom(), String.t()}

  @doc "List the selected models with fixture status and optional support tiers."
  @spec available(map(), MapSet.t(), statuses(), map()) :: :ok
  def available(models, implemented, statuses, options) do
    models
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.each(fn {provider, provider_models} ->
      filtered = filter_by_specs(provider_models, provider, options.sample_specs)

      unless Enum.empty?(filtered) do
        summary =
          if MapSet.member?(implemented, provider) do
            passing = Enum.count(filtered, &(statuses["#{provider}:#{&1["id"]}"] == "pass"))
            " (#{passing}/#{length(filtered)} passing)"
          else
            " (no provider yet)"
          end

        Mix.shell().info(
          provider_heading(provider) <> IO.ANSI.faint() <> summary <> IO.ANSI.reset()
        )

        Enum.each(filtered, fn model ->
          status = statuses["#{provider}:#{model["id"]}"]
          print_model_with_status(model, provider, status, options.evidence, options.operation)
        end)

        Mix.shell().info("")
      end
    end)

    implemented_count = Enum.count(models, fn {p, _} -> MapSet.member?(implemented, p) end)

    Mix.shell().info(
      IO.ANSI.faint() <>
        "#{implemented_count}/#{map_size(models)} providers implemented • #{model_count(models)} models • #{options.tested} tested • #{pass_count(statuses)} passing • #{options.excluded} excluded\n" <>
        IO.ANSI.reset()
    )
  end

  @doc "Show recorded results by provider and count all registry models in the overall total."
  @spec status(map(), MapSet.t(), statuses()) :: :ok
  def status(models, implemented, statuses) do
    Mix.shell().info("\n----------------------------------------------------")
    Mix.shell().info("Model Coverage Status")
    Mix.shell().info("----------------------------------------------------\n")

    models
    |> Enum.filter(fn {provider, entries} ->
      entries != [] and MapSet.member?(implemented, provider)
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.each(fn {provider, entries} ->
      Mix.shell().info(provider_heading(provider))

      counts =
        entries
        |> Enum.sort_by(& &1["id"])
        |> Enum.frequencies_by(fn model ->
          status = Map.get(statuses, "#{provider}:#{model["id"]}", "untested")
          print_model_status(model, status)
          status
        end)

      pass = Map.get(counts, "pass", 0)
      fail = Map.get(counts, "fail", 0)
      excluded = Map.get(counts, "excluded", 0)
      untested = Map.get(counts, "untested", 0)
      pass_pct = percentage(pass, length(entries))

      Mix.shell().info(
        "  " <>
          IO.ANSI.faint() <>
          "#{pass} pass, #{fail} fail, #{excluded} excluded, #{untested} untested | #{pass_pct}% coverage" <>
          IO.ANSI.reset()
      )

      Mix.shell().info("")
    end)

    total = model_count(models)
    passing = pass_count(statuses)

    Mix.shell().info(
      "Overall Coverage: #{passing}/#{total} models validated (#{percentage(passing, total)}%)\n"
    )
  end

  defp provider_heading(provider) do
    IO.ANSI.cyan() <> IO.ANSI.bright() <> provider_name(provider) <> IO.ANSI.reset()
  end

  defp model_count(models),
    do: Enum.reduce(models, 0, fn {_, entries}, count -> count + length(entries) end)

  defp pass_count(statuses), do: Enum.count(statuses, fn {_, status} -> status == "pass" end)
  defp percentage(_, 0), do: 0.0
  defp percentage(passing, total), do: Float.round(passing / total * 100, 1)

  @doc "Group matching models by status. Only current, active passes count in the overall total."
  @spec enhanced([model_key()], [map()], statuses(), integer(), DateTime.t()) :: :ok | :error
  def enhanced(models, results, statuses, elapsed_ms, now) do
    Mix.shell().info("\n" <> String.duplicate("━", 60))
    Mix.shell().info("  Enhanced Coverage Report")
    Mix.shell().info(String.duplicate("━", 60) <> "\n")

    by_model = Map.new(results, &{{&1.provider, &1.model_id}, &1})

    rows =
      Enum.map(models, fn {provider, model_id} = key ->
        spec = "#{provider}:#{model_id}"

        model =
          case LLMDB.model(spec) do
            {:ok, model} -> model
            {:error, _} -> nil
          end

        result = Map.get(by_model, key)

        group =
          cond do
            ScenarioCatalog.historical_model?(spec) -> :historical
            model && LLMDB.Model.retired?(model, now) -> :retired
            result && result.status == :pass -> :passing
            result -> :failing
            model && statuses[spec] == "pass" -> :passing
            true -> :untested
          end

        %{provider: provider, id: model_id, model: model, result: result, group: group}
      end)

    rows
    |> Enum.group_by(& &1.provider)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.each(fn {provider, entries} -> print_provider(provider, entries, now) end)

    active =
      rows
      |> Enum.filter(&active?/1)
      |> MapSet.new(&{&1.provider, &1.id})

    passing =
      Enum.count(
        results,
        &(&1.status == :pass and MapSet.member?(active, {&1.provider, &1.model_id}))
      )

    if MapSet.size(active) > 0 do
      total = MapSet.size(active)
      Mix.shell().info(String.duplicate("━", 60))

      print_coverage(
        "Overall Coverage: #{passing}/#{total} active models passing",
        percentage(passing, total),
        elapsed_ms
      )
    end

    outcome(results)
  end

  defp active?(row), do: row.group not in [:historical, :retired]

  defp print_provider(provider, entries, now) do
    Mix.shell().info(
      IO.ANSI.cyan() <>
        IO.ANSI.bright() <>
        provider_name(provider) <>
        " (#{length(entries)} models)" <>
        IO.ANSI.reset()
    )

    Mix.shell().info(String.duplicate("━", 60) <> "\n")

    groups = Enum.group_by(entries, & &1.group)

    for {group, title} <- [
          passing: "PASSING FIXTURES",
          failing: "FAILING FIXTURES",
          untested: "UNTESTED",
          historical: "HISTORICAL",
          retired: "RETIRED"
        ],
        rows = Map.get(groups, group, []),
        rows != [] do
      Mix.shell().info(IO.ANSI.bright() <> title <> " (#{length(rows)}):" <> IO.ANSI.reset())

      Enum.each(rows, fn row ->
        {icon, color} = marker(group, row.result)
        print_model_entry(row.id, row.model, row.result, icon, color, now)
      end)

      Mix.shell().info("")
    end

    active = Enum.count(entries, &active?/1)
    passing = length(Map.get(groups, :passing, []))

    if active > 0 do
      Mix.shell().info(
        IO.ANSI.bright() <>
          "Summary: #{passing}/#{active} active models tested (#{percentage(passing, active)}% coverage)" <>
          IO.ANSI.reset()
      )
    end

    Mix.shell().info("")
  end

  defp marker(:historical, nil), do: {"○", IO.ANSI.faint()}
  defp marker(:historical, result), do: marker(:retired, result)
  defp marker(:retired, %{status: :pass}), do: marker(:passing, nil)
  defp marker(:retired, %{status: :fail}), do: marker(:failing, nil)
  defp marker(:retired, _), do: {"❌", IO.ANSI.faint()}
  defp marker(:passing, _), do: {"✓", IO.ANSI.green()}
  defp marker(:failing, _), do: {"✗", IO.ANSI.red()}
  defp marker(:untested, _), do: {"○", IO.ANSI.yellow()}

  defp print_model_entry(model_id, llmdb_model, result, icon, color, now) do
    lifecycle_info = format_lifecycle_info(llmdb_model, now)

    Mix.shell().info("  #{color}#{icon}#{IO.ANSI.reset()} #{model_id}#{lifecycle_info}")

    if llmdb_model do
      if llmdb_model.aliases && not Enum.empty?(llmdb_model.aliases) do
        aliases_text = Enum.join(llmdb_model.aliases, ", ")
        Mix.shell().info("      #{IO.ANSI.faint()}aliases: #{aliases_text}#{IO.ANSI.reset()}")
      end

      if llmdb_model.lifecycle do
        replacement = Map.get(llmdb_model.lifecycle, :replacement)

        if replacement do
          Mix.shell().info(
            "      #{IO.ANSI.faint()}replacement: #{replacement}#{IO.ANSI.reset()}"
          )
        end
      end
    end

    if result do
      if result.fixtures && !Enum.empty?(result.fixtures) do
        fixtures_text = Enum.join(result.fixtures, ", ")

        last_tested =
          if result[:last_checked], do: " | last tested: #{result[:last_checked]}", else: ""

        Mix.shell().info(
          "      #{IO.ANSI.faint()}fixtures: #{length(result.fixtures)} (#{fixtures_text})#{last_tested}#{IO.ANSI.reset()}"
        )
      end

      if result.error do
        Mix.shell().info("      #{IO.ANSI.faint()}#{result.error}#{IO.ANSI.reset()}")
      end
    end
  end

  defp format_lifecycle_info(nil, _now), do: ""

  defp format_lifecycle_info(llmdb_model, now) do
    status = LLMDB.Model.effective_status(llmdb_model, now)
    retires_at = Map.get(llmdb_model.lifecycle || %{}, :retires_at)

    case {status, retires_at} do
      {"deprecated", retires_at} when not is_nil(retires_at) ->
        " #{IO.ANSI.yellow()}(deprecated, retires #{retires_at})#{IO.ANSI.reset()}"

      {"deprecated", nil} ->
        " #{IO.ANSI.yellow()}(deprecated)#{IO.ANSI.reset()}"

      {"retired", retires_at} when not is_nil(retires_at) ->
        " #{IO.ANSI.faint()}(retired #{retires_at})#{IO.ANSI.reset()}"

      {"retired", nil} ->
        " #{IO.ANSI.faint()}(retired)#{IO.ANSI.reset()}"

      _ ->
        ""
    end
  end

  @doc "Report completed tests by provider. Return an error if any completed test failed."
  @spec summary([map()], integer()) :: :ok | :error
  def summary(results, elapsed_ms) do
    Mix.shell().info("\n----------------------------------------------------")
    Mix.shell().info("  Summary")
    Mix.shell().info("----------------------------------------------------\n")

    tested = Enum.reject(results, &(&1.status == :skipped))

    tested
    |> Enum.group_by(& &1.provider)
    |> Enum.sort_by(fn {provider, _} -> provider end)
    |> Enum.each(fn {provider, provider_results} ->
      Mix.shell().info(provider_heading(provider))

      provider_results
      |> Enum.sort_by(& &1.model_id)
      |> Enum.each(&print_result/1)

      Mix.shell().info("")
    end)

    total_tested = length(tested)
    passing = Enum.count(tested, &(&1.status == :pass))

    if total_tested > 0 do
      print_coverage(
        "Coverage: #{passing}/#{total_tested} passing",
        percentage(passing, total_tested),
        elapsed_ms
      )
    end

    outcome(tested)
  end

  defp outcome(results), do: if(Enum.all?(results, &(&1.status == :pass)), do: :ok, else: :error)

  defp print_coverage(title, pct, elapsed_ms) do
    color = if pct == 100.0, do: IO.ANSI.green(), else: IO.ANSI.yellow()
    elapsed_sec = Float.round(elapsed_ms / 1000, 1)
    Mix.shell().info(color <> "#{title} (#{pct}%)" <> IO.ANSI.reset() <> " in #{elapsed_sec}s\n")
  end

  defp print_result(result) do
    icon =
      case result.status do
        :pass -> IO.ANSI.green() <> "PASS"
        :fail -> IO.ANSI.red() <> "FAIL"
      end

    Mix.shell().info("  #{icon} #{result.model_id}#{IO.ANSI.reset()}")

    if result.fixtures && !Enum.empty?(result.fixtures) do
      fixtures_text = Enum.join(result.fixtures, ", ")
      Mix.shell().info("       #{IO.ANSI.faint()}fixtures: #{fixtures_text}#{IO.ANSI.reset()}")
    end

    if result.error do
      Mix.shell().info("       #{IO.ANSI.faint()}#{result.error}#{IO.ANSI.reset()}")
    end
  end

  defp print_model_with_status(model, provider, status, evidence, selected_operation) do
    status_icon =
      case status do
        "pass" -> IO.ANSI.green() <> "✓" <> IO.ANSI.reset()
        "fail" -> IO.ANSI.red() <> "✗" <> IO.ANSI.reset()
        "excluded" -> IO.ANSI.yellow() <> "⊘" <> IO.ANSI.reset()
        _ -> IO.ANSI.faint() <> "•" <> IO.ANSI.reset()
      end

    support_text = evidence_support_text(evidence, provider, model, selected_operation)

    Mix.shell().info("  #{status_icon} #{model["id"]}#{tier_text(model)}#{support_text}")
  end

  defp evidence_support_text(nil, _provider, _model, _selected_operation), do: ""

  defp evidence_support_text(evidence, provider, model, selected_operation) do
    operation = support_operation(model, selected_operation)
    model_spec = "#{provider}:#{model["id"]}"

    declared? =
      case LLMDB.model(model_spec) do
        {:ok, resolved} -> ReqLLM.ModelOperation.supported?(resolved, operation)
        _error -> false
      end

    support =
      Evidence.support_status(evidence, model_spec, operation,
        declared?: declared?,
        as_of: DateTime.utc_now()
      )

    IO.ANSI.faint() <> " [support: #{support.tier}]" <> IO.ANSI.reset()
  end

  @doc "Use the model type to select the support tier when listing all operations."
  @spec support_operation(map(), atom()) :: atom()
  def support_operation(model, :all) do
    ReqLLM.ModelOperation.normalize(model["type"])
  end

  def support_operation(_model, selected_operation), do: selected_operation

  defp print_model_status(model, status) do
    {status_icon, status_color} =
      case status do
        "pass" -> {"✓", IO.ANSI.green()}
        "fail" -> {"✗", IO.ANSI.red()}
        "excluded" -> {"−", IO.ANSI.yellow()}
        "untested" -> {"?", IO.ANSI.faint()}
        _ -> {"?", IO.ANSI.faint()}
      end

    Mix.shell().info(
      "  #{status_color}#{status_icon}#{IO.ANSI.reset()} #{model["id"]}#{tier_text(model)}"
    )
  end

  defp tier_text(model) do
    tier_color =
      case model["tier"] do
        "flagship" -> IO.ANSI.yellow()
        "fast" -> IO.ANSI.green()
        "experimental" -> IO.ANSI.magenta()
        _ -> ""
      end

    if model["tier"], do: " #{tier_color}(#{model["tier"]})#{IO.ANSI.reset()}", else: ""
  end

  defp filter_by_specs(models, _provider, nil), do: models

  defp filter_by_specs(models, provider, specs) do
    Enum.filter(models, fn model ->
      Enum.member?(specs, "#{provider}:#{model["id"]}")
    end)
  end

  defp provider_name(provider) when is_atom(provider) do
    provider |> to_string() |> provider_name()
  end

  defp provider_name("anthropic"), do: "Anthropic"
  defp provider_name("openai"), do: "OpenAI"
  defp provider_name("google"), do: "Google"
  defp provider_name("groq"), do: "Groq"
  defp provider_name("xai"), do: "xAI"
  defp provider_name("openrouter"), do: "OpenRouter"
  defp provider_name(provider), do: String.capitalize(provider)
end
