defmodule ReqLLM.Billing do
  @moduledoc false

  alias ReqLLM.Billing.Component
  alias ReqLLM.MapAccess
  alias ReqLLM.Pricing
  alias ReqLLM.Usage.Image
  alias ReqLLM.Usage.Tool

  @token_meters [:input, :output, :reasoning, :cache_read, :cache_write]
  @modality_meters ~w(text_input_tokens image_input_tokens text_cache_read_tokens image_cache_read_tokens image_output_tokens)

  @spec calculate(map(), LLMDB.Model.t() | nil, map() | keyword()) :: {:ok, map() | nil}
  def calculate(usage, model, context \\ %{}) do
    case calculate_with_diagnostics(usage, model, context) do
      {:error, _reason} -> {:ok, nil}
      result -> result
    end
  end

  @spec calculate_with_diagnostics(map(), LLMDB.Model.t() | nil, map() | keyword()) ::
          {:ok, map() | nil} | {:error, {:missing_component, atom() | String.t()}}
  def calculate_with_diagnostics(usage, model, context \\ %{})
  def calculate_with_diagnostics(_usage, nil, _context), do: {:ok, nil}

  def calculate_with_diagnostics(usage, %LLMDB.Model{} = model, context) when is_map(usage) do
    raw_components = Pricing.components(model)

    with true <- raw_components != [],
         true <-
           Tool.valid_usage?(MapAccess.get_raw(usage, :tool_usage)) and
             Image.valid_usage?(MapAccess.get_raw(usage, :image_usage)),
         parsed_components <- Enum.map(raw_components, &Component.from/1),
         {:ok, meters} <- meters(usage, parsed_components),
         {:ok, modality} <- modality_counts(usage, model, parsed_components, meters),
         meters <- Map.put(meters, :modality, modality),
         {:ok, write_groups} <- cache_write_groups(usage, meters),
         {:ok, context} <- selection_context(context, meters),
         selection <- LLMDB.Pricing.components_for(model, context),
         main_meters <- if(write_groups, do: %{meters | cache_write: 0}, else: meters),
         {:ok, rates, modifiers, unresolved} <-
           selected_components(selection, main_meters, usage),
         :ok <- validate_coverage(rates, unresolved, main_meters, usage),
         true <-
           tool_coverage?(rates, usage) and image_coverage?(rates, main_meters, usage, model),
         main_rates <-
           if(write_groups, do: Enum.reject(rates, &(meter_key(&1) == :cache_write)), else: rates),
         {:ok, items} <-
           price_components(
             main_rates,
             main_meters,
             usage,
             {rates, modifiers},
             {model, raw_components, context, priced_facts(raw_components, context)}
           ),
         {:ok, write_items} <-
           price_cache_write_groups(
             model,
             raw_components,
             context,
             meters,
             usage,
             write_groups
           ) do
      {:ok, cost_summary(items ++ write_items, model)}
    else
      {:error, {:missing_component, _meter}} = error -> error
      _ -> {:ok, nil}
    end
  end

  defp selection_context(context, meters) when is_list(context) do
    if Keyword.keyword?(context),
      do: selection_context(Map.new(context), meters),
      else: :error
  end

  defp selection_context(context, meters) when is_map(context) do
    if MapAccess.get(context, :service_tier) in ["auto", :auto] do
      :error
    else
      {:ok, context |> Map.delete("input_tokens") |> Map.put(:input_tokens, meters.prompt)}
    end
  end

  defp selection_context(_, _), do: :error

  defp meters(usage, components) do
    input = usage_number(usage, [:input_tokens, :input])
    output = usage_number(usage, [:output_tokens, :output])
    cache_read = usage_number(usage, [:cache_read_tokens, :cached_tokens, :cached_input], 0)

    cache_write =
      usage_number(usage, [:cache_write_tokens, :cache_creation_tokens, :cache_creation], 0)

    reasoning = usage_number(usage, [:reasoning_tokens, :reasoning], 0)

    includes_cached =
      Map.get(usage, :input_includes_cached, Map.get(usage, "input_includes_cached", true))

    reported = MapAccess.get_raw(usage, :usage_reported, %{})
    input_reported = MapAccess.get_raw(reported, :input, not is_nil(input))
    output_reported = MapAccess.get_raw(reported, :output, not is_nil(output))
    input = if is_nil(input), do: 0, else: input
    output = if is_nil(output), do: 0, else: output
    complete = MapAccess.get_raw(usage, :billing_usage_complete) in [nil, true]
    add_reasoning = MapAccess.get_raw(usage, :add_reasoning_to_cost, false)

    if is_map(reported) and is_boolean(input_reported) and is_boolean(output_reported) and
         valid_token_count?(input) and valid_token_count?(output) and
         valid_token_count?(cache_read) and valid_token_count?(cache_write) and
         valid_token_count?(reasoning) and is_boolean(includes_cached) and
         is_boolean(add_reasoning) and
         (input_reported or not input_component?(components)) and
         (output_reported or
            not token_component?(components, :output)) and complete do
      uncached = if includes_cached, do: input - cache_read - cache_write, else: input
      prompt = if includes_cached, do: input, else: input + cache_read + cache_write

      if uncached >= 0 do
        {:ok,
         %{
           input: uncached,
           output: output,
           cache_read: cache_read,
           cache_write: cache_write,
           reasoning: reasoning,
           prompt: if(input_reported, do: prompt),
           input_reported: input_reported,
           output_reported: output_reported,
           add_reasoning: add_reasoning
         }}
      else
        :error
      end
    else
      :error
    end
  end

  defp modality_counts(usage, model, components, meters) do
    if Enum.any?(components, &(&1.meter in @modality_meters)) do
      input_details = MapAccess.get(usage, :input_tokens_details, %{})
      output_details = MapAccess.get(usage, :output_tokens_details)
      text = MapAccess.get(input_details, :text_tokens)
      image = MapAccess.get(input_details, :image_tokens)

      output =
        if is_map(output_details),
          do: MapAccess.get(output_details, :image_tokens),
          else: meters.output

      output_text =
        if is_map(output_details), do: MapAccess.get(output_details, :text_tokens), else: 0

      total = usage_number(usage, [:total_tokens])

      if model.modalities[:output] == [:image] and meters.input_reported and
           meters.output_reported and
           (is_nil(total) or total == meters.prompt + meters.output) and
           (is_nil(output_details) or is_map(output_details)) and
           not Enum.any?(components, &(meter_key(&1) in @token_meters)) and
           valid_token_count?(text) and valid_token_count?(image) and
           text + image == meters.input and valid_token_count?(output) and
           output == meters.output and output_text == 0 and
           meters.cache_read == 0 and meters.cache_write == 0 and meters.reasoning == 0 do
        {:ok,
         %{
           "text_input_tokens" => text,
           "image_input_tokens" => image,
           "image_output_tokens" => output,
           "text_cache_read_tokens" => 0,
           "image_cache_read_tokens" => 0
         }}
      else
        :error
      end
    else
      {:ok, nil}
    end
  end

  defp usage_number(usage, keys, default \\ nil) do
    case keys |> Enum.map(&MapAccess.get_raw(usage, &1)) |> Enum.find(&(not is_nil(&1))) do
      nil -> default
      value -> value
    end
  end

  defp valid_count?(value), do: is_number(value) and value >= 0
  defp valid_token_count?(value), do: is_integer(value) and value >= 0

  defp token_component?(components, key) do
    Enum.any?(components, &(meter_key(&1) == key))
  end

  defp input_component?(components) do
    Enum.any?(components, &(meter_key(&1) in [:input, :cache_read, :cache_write]))
  end

  defp cache_write_groups(usage, meters) do
    case MapAccess.get(usage, :cache_write_tokens_by_ttl) do
      nil ->
        {:ok, nil}

      groups when is_map(groups) ->
        normalized =
          Map.new(groups, fn {ttl, count} ->
            {if(is_atom(ttl) or is_binary(ttl), do: to_string(ttl), else: nil), count}
          end)

        if map_size(normalized) == map_size(groups) and
             Enum.all?(normalized, fn {ttl, count} ->
               is_binary(ttl) and valid_token_count?(count)
             end) and
             Enum.sum(Map.values(normalized)) == meters.cache_write do
          {:ok, Map.reject(normalized, fn {_ttl, count} -> count == 0 end)}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp price_cache_write_groups(_model, _raw_components, _context, _meters, _usage, nil),
    do: {:ok, []}

  defp price_cache_write_groups(model, raw_components, context, meters, usage, groups) do
    Enum.reduce_while(groups, {:ok, []}, fn {ttl, count}, {:ok, items} ->
      group_meters = %{
        meters
        | input: 0,
          output: 0,
          reasoning: 0,
          cache_read: 0,
          cache_write: count
      }

      group_context = context |> Map.delete("cache_ttl") |> Map.put(:cache_ttl, ttl)

      group_facts =
        raw_components
        |> priced_facts(group_context)
        |> Map.delete("cache_ttl")
        |> Map.put(:cache_ttl, ttl)

      selection = LLMDB.Pricing.components_for(model, group_context)

      with {:ok, rates, modifiers, unresolved} <-
             selected_components(selection, group_meters, usage),
           :ok <- validate_coverage(rates, unresolved, group_meters, usage),
           write_rates <- Enum.filter(rates, &(meter_key(&1) == :cache_write)),
           {:ok, write_items} <-
             price_components(
               write_rates,
               group_meters,
               usage,
               {rates, modifiers},
               {model, raw_components, group_context, group_facts}
             ) do
        {:cont, {:ok, items ++ write_items}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp selected_components(selection, meters, usage) do
    selected = Enum.map(selection.components, &Component.from/1)
    unresolved = Enum.map(selection.unresolved, &Component.from/1)
    rates = Enum.reject(selected, &modifier?/1)
    modifiers = Enum.filter(selected, &modifier?/1)

    billable =
      Enum.any?(selected ++ unresolved, fn component ->
        not modifier?(component) and relevant?(component, meters, usage)
      end)

    if Enum.any?(unresolved, fn component ->
         if modifier?(component), do: billable, else: relevant?(component, meters, usage)
       end) or
         Enum.any?(modifiers, &unsupported_modifier?/1) or
         Enum.any?(rates, &unsupported_rate?/1) do
      :error
    else
      {:ok, rates, modifiers, unresolved}
    end
  end

  defp modifier?(%Component{kind: nil, multiplier: multiplier}) when is_number(multiplier),
    do: true

  defp modifier?(%Component{kind: nil, applies_to: targets}) when is_list(targets), do: true
  defp modifier?(%Component{kind: nil, id: "pricing." <> _}), do: true
  defp modifier?(_), do: false

  defp unsupported_modifier?(%Component{
         multiplier: multiplier,
         applies_to: targets,
         charge_scope: scope
       }) do
    not (is_number(multiplier) and multiplier >= 0 and is_list(targets) and targets != [] and
           Enum.all?(targets, &valid_modifier_target?/1) and scope in [nil, "full_request"])
  end

  defp valid_modifier_target?(target) when is_binary(target) do
    case String.split(target, "*") do
      [exact] -> exact != ""
      [prefix, ""] -> String.ends_with?(prefix, ".") and byte_size(prefix) > 1
      _ -> false
    end
  end

  defp valid_modifier_target?(_), do: false

  defp unsupported_rate?(%Component{kind: nil}), do: true

  defp unsupported_rate?(%Component{charge_scope: scope}) when scope not in [nil, "full_request"],
    do: true

  defp unsupported_rate?(_), do: false

  defp relevant?(%Component{} = component, meters, usage) do
    case meter_key(component) do
      key when key in @token_meters ->
        Map.fetch!(meters, key) > 0

      _ ->
        case component_count(component, meters, usage) do
          {:ok, count} -> count > 0
          _ -> true
        end
    end
  end

  defp validate_coverage(rates, unresolved, meters, usage) do
    selected_keys = Enum.map(rates, &meter_key/1)
    candidate_keys = selected_keys ++ Enum.map(unresolved, &meter_key/1)

    required_keys =
      @token_meters
      |> Enum.filter(&(Map.fetch!(meters, &1) > 0))
      |> Enum.reject(&(&1 == :reasoning and :reasoning not in candidate_keys))

    required_keys =
      if meters.modality do
        Enum.reject(required_keys, &(&1 in [:input, :output, :cache_read])) ++
          for {key, count} <- meters.modality, count > 0, do: key
      else
        required_keys
      end

    active_keys =
      rates
      |> Enum.filter(&relevant?(&1, meters, usage))
      |> Enum.map(&meter_key/1)

    missing_keys = Enum.reject(required_keys, &(&1 in selected_keys))

    cond do
      missing_keys != [] -> {:error, {:missing_component, hd(missing_keys)}}
      length(active_keys) != length(Enum.uniq(active_keys)) -> :error
      true -> :ok
    end
  end

  defp tool_coverage?(rates, usage) do
    usage
    |> MapAccess.get(:tool_usage, %{})
    |> Tool.normalize()
    |> Enum.all?(fn {tool, entry} ->
      count = MapAccess.get(entry, :count)
      unit = Tool.normalize_unit(MapAccess.get(entry, :unit))

      valid_count?(count) and
        (count == 0 or
           Enum.any?(rates, fn
             %Component{kind: :tools, tool: rate_tool, unit: rate_unit}
             when (is_atom(rate_tool) or is_binary(rate_tool)) and not is_nil(rate_tool) ->
               to_string(rate_tool) == to_string(tool) and rate_unit in [nil, unit]

             _ ->
               false
           end))
    end)
  end

  defp image_coverage?(rates, meters, usage, model) do
    generated =
      usage
      |> MapAccess.get(:image_usage, %{})
      |> Image.normalize()
      |> MapAccess.get(:generated, %{})

    count = MapAccess.get(generated, :count, 0)
    size = MapAccess.get(generated, :size_class)

    valid_count?(count) and
      (count == 0 or
         image_token_coverage?(rates, meters, model) or
         Enum.any?(rates, fn
           %Component{kind: :images, size_class: rate_size} -> rate_size in [nil, size]
           _ -> false
         end))
  end

  defp image_token_coverage?(rates, meters, model) do
    if is_map(meters.modality) do
      Map.get(meters.modality, "image_output_tokens", 0) > 0
    else
      model.modalities[:output] == [:image] and meters.output > 0 and
        Enum.any?(rates, &(meter_key(&1) == :output))
    end
  end

  defp price_components(
         rates,
         meters,
         usage,
         {resolution_rates, modifiers},
         {model, raw_components, context, facts}
       ) do
    meters = %{
      meters
      | add_reasoning:
          meters.add_reasoning and not Enum.any?(rates, &(meter_key(&1) == :reasoning))
    }

    entries = Enum.map(rates, &{&1, component_count(&1, meters, usage)})
    billable = for {component, {:ok, count}} <- entries, count > 0, do: component
    legacy_lookup = legacy_rate_lookup(resolution_rates, modifiers)

    with {:ok, lookup} <- rate_lookup(model, raw_components, context, billable, legacy_lookup) do
      price_entries(entries, lookup, legacy_lookup, usage, facts)
    end
  end

  defp price_entries(entries, lookup, legacy_lookup, usage, facts) do
    entries
    |> Enum.reduce_while({:ok, []}, fn {component, count}, {:ok, items} ->
      with {:ok, count} <- count,
           lookup <- if(count == 0, do: legacy_lookup, else: lookup),
           {:ok, rate, per, rate_inputs} <- lookup.(component) do
        item = %{
          id: component.id,
          component: Component.id_string(component) || component.id,
          count: count,
          quantity: count,
          kind: component.kind,
          meter: component_meter(component),
          unit: component_unit(component, usage),
          rate_inputs: rate_inputs,
          pricing_context: facts,
          rate: rate,
          per: per,
          cost: Float.round(count / per * rate, 6)
        }

        {:cont, {:ok, [item | items]}}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp rate_lookup(_model, _raw_components, _context, [], legacy_lookup),
    do: {:ok, legacy_lookup}

  defp rate_lookup(model, raw_components, context, rates, legacy_lookup) do
    with {:module, pricing} <- Code.ensure_loaded(LLMDB.Pricing),
         true <- function_exported?(pricing, :resolve, 2) do
      catalog_rate_lookup(pricing, model, raw_components, context, rates, legacy_lookup)
    else
      _ -> {:ok, legacy_lookup}
    end
  end

  defp legacy_rate_lookup(resolution_rates, modifiers) do
    by_id = Map.new(resolution_rates, &{Component.id_string(&1), &1})

    fn component ->
      with {:ok, rate, per, inputs} <- resolve_rate(component, by_id, []),
           {:ok, adjusted_rate, applied} <- apply_modifiers(component, rate, modifiers) do
        {:ok, adjusted_rate, per, %{inputs | multipliers: inputs.multipliers ++ applied}}
      end
    end
  end

  defp catalog_rate_lookup(pricing, model, raw_components, context, rates, legacy_lookup) do
    meter_key = Function.capture(pricing, :meter_key, 1)
    resolve = Function.capture(pricing, :resolve, 2)
    components = Map.new(raw_components, &{MapAccess.get(&1, :id), &1})

    keys =
      Map.new(rates, fn %{id: id} ->
        {id, meter_key.(Map.fetch!(components, id))}
      end)

    with {:ok, %{rates: resolved}} <- resolve.(model, context: context, meters: Map.values(keys)) do
      {:ok,
       fn component ->
         case Map.get(resolved, Map.fetch!(keys, component.id)) do
           %{component_id: id, rate: rate, per: per} = entry ->
             if id == Component.id_string(component) do
               modifier_ids = Map.get(entry, :modifier_ids, [])

               rate_inputs =
                 if is_nil(component.derives_from) and modifier_ids == [] do
                   %{rate: rate, per: per, multipliers: []}
                 else
                   resolved_rate_inputs(component, rate, per, legacy_lookup)
                 end

               {:ok, rate, per, rate_inputs}
             else
               :error
             end

           _ ->
             :error
         end
       end}
    end
  end

  defp resolved_rate_inputs(component, rate, per, legacy_lookup) do
    case legacy_lookup.(component) do
      {:ok, _legacy_rate, _legacy_per, rate_inputs} -> rate_inputs
      _ -> %{rate: rate, per: per, multipliers: []}
    end
  end

  defp resolve_rate(%Component{derives_from: nil, rate: rate, per: per}, _by_id, _visited)
       when is_number(rate) and rate >= 0 and is_number(per) and per > 0,
       do: {:ok, rate, per, %{rate: rate, per: per, multipliers: []}}

  defp resolve_rate(
         %Component{derives_from: base_id, multiplier: multiplier} = component,
         by_id,
         visited
       )
       when is_binary(base_id) and is_number(multiplier) and multiplier >= 0 do
    with false <- base_id in visited,
         {:ok, base_rate, base_per, inputs} <-
           resolve_rate(by_id[base_id], by_id, [base_id | visited]),
         per <- component.per || base_per,
         true <- is_number(per) and per > 0 do
      {:ok, base_rate * multiplier * per / base_per, per,
       %{inputs | multipliers: inputs.multipliers ++ [multiplier]}}
    else
      _ -> :error
    end
  end

  defp resolve_rate(_, _, _), do: :error

  defp apply_modifiers(component, rate, modifiers) do
    id = Component.id_string(component)

    if is_binary(id) do
      applied =
        modifiers
        |> Enum.filter(fn modifier ->
          Enum.any?(modifier.applies_to, &target_matches?(&1, id))
        end)
        |> Enum.map(& &1.multiplier)

      {:ok, rate * Enum.reduce(applied, 1.0, &(&2 * &1)), applied}
    else
      :error
    end
  end

  defp target_matches?(target, id) do
    case String.split(target, ".*", parts: 2) do
      [prefix, ""] -> String.starts_with?(id, prefix <> ".")
      _ -> target == id
    end
  end

  defp component_count(%Component{kind: :tokens} = component, meters, _usage) do
    case meter_key(component) do
      :output ->
        {:ok, meters.output + if(meters.add_reasoning, do: meters.reasoning, else: 0)}

      key when key in @token_meters ->
        {:ok, Map.fetch!(meters, key)}

      key when key in @modality_meters and is_map(meters.modality) ->
        Map.fetch(meters.modality, key)

      _ ->
        :error
    end
  end

  defp component_count(%Component{kind: :tools, tool: tool, unit: unit}, _meters, usage) do
    entry = usage |> MapAccess.get(:tool_usage, %{}) |> Tool.entry(tool)
    count = MapAccess.get(entry, :count, 0)
    reported_unit = Tool.normalize_unit(MapAccess.get(entry, :unit))

    if valid_count?(count) and (count == 0 or unit == nil or unit == reported_unit),
      do: {:ok, count},
      else: :error
  end

  defp component_count(%Component{kind: :images, size_class: size}, _meters, usage) do
    count = Image.count_generated(usage, size)
    if valid_count?(count), do: {:ok, count}, else: :error
  end

  defp component_count(%Component{kind: :storage, meter: meter, id: id}, _meters, usage) do
    count = MapAccess.get(usage, meter || "storage")
    count = if is_nil(count) and id != "storage.cache", do: 0, else: count
    if valid_count?(count), do: {:ok, count}, else: :error
  end

  defp component_count(_, _, _), do: :error

  defp meter_key(%Component{kind: :tokens} = component) do
    id = Component.id_string(component) || ""

    cond do
      String.starts_with?(id, "token.cache_read") or id == "token.cache" or
          String.starts_with?(id, "token.cache.") ->
        :cache_read

      String.starts_with?(id, "token.cache_write") ->
        :cache_write

      String.starts_with?(id, "token.input") ->
        :input

      String.starts_with?(id, "token.output") ->
        :output

      String.starts_with?(id, "token.reasoning") ->
        :reasoning

      true ->
        component.meter
    end
  end

  defp meter_key(%Component{kind: :tools, tool: tool, unit: unit}), do: {:tool, tool, unit}
  defp meter_key(%Component{kind: :images, size_class: size}), do: {:image, size}
  defp meter_key(%Component{kind: :storage, meter: meter}), do: {:storage, meter}
  defp meter_key(component), do: component.id

  # Keep scalar comparison inputs without copying request data that a condition
  # only checks for presence, such as an entire request body.
  defp priced_facts(raw_components, context) do
    raw_components
    |> Enum.flat_map(
      &[MapAccess.get_raw(&1, :applies_when), MapAccess.get_raw(&1, :excludes_when)]
    )
    |> Enum.filter(&is_map/1)
    |> Enum.reduce(%{}, &project_facts(&1, context, &2))
  end

  defp project_facts(conditions, context, facts) do
    Enum.reduce(conditions, facts, fn {key, expected}, facts ->
      actual = Map.get(context, key, MapAccess.get_raw(context, key))

      case project_fact(expected, actual, Map.get(facts, key)) do
        value when value in [nil, %{}] -> facts
        value -> Map.put(facts, key, value)
      end
    end)
  end

  defp project_fact(expected, actual, prior) when is_map(expected) do
    cond do
      comparison?(expected) -> if is_number(actual), do: actual
      is_map(actual) -> project_facts(expected, actual, prior || %{})
      true -> nil
    end
  end

  defp project_fact(true, actual, _prior) when not is_boolean(actual), do: nil

  defp project_fact(expected, actual, _prior)
       when (is_binary(expected) and is_binary(actual)) or
              (is_number(expected) and is_number(actual)) or
              (is_atom(expected) and not is_nil(expected) and is_atom(actual)),
       do: actual

  defp project_fact(_expected, _actual, _prior), do: nil

  defp comparison?(expected),
    do: Enum.any?(Map.keys(expected), &(&1 in [:gt, "gt", :gte, "gte", :lt, "lt", :lte, "lte"]))

  defp component_meter(%Component{} = component) do
    case meter_key(component) do
      value when is_atom(value) and not is_nil(value) -> Atom.to_string(value)
      value when is_binary(value) -> value
      {:tool, tool, _unit} -> Tool.normalize_unit(tool)
      {:image, _size} -> "generated"
      {:storage, meter} -> Tool.normalize_unit(meter) || "storage"
      _ -> nil
    end
  end

  defp component_unit(%Component{kind: :tokens}, _usage), do: "token"
  defp component_unit(%Component{kind: :images}, _usage), do: "image"

  defp component_unit(%Component{kind: :tools, tool: tool, unit: unit}, usage) do
    reported =
      usage |> MapAccess.get(:tool_usage, %{}) |> Tool.entry(tool) |> MapAccess.get(:unit)

    unit || Tool.normalize_unit(reported)
  end

  defp component_unit(%Component{unit: unit}, _usage), do: unit

  defp cost_summary(items, model) do
    totals =
      Enum.reduce(items, %{tokens: 0.0, tools: 0.0, images: 0.0, storage: 0.0}, fn item, acc ->
        Map.update!(acc, item.kind, &Float.round(&1 + item.cost, 6))
      end)

    currency = MapAccess.get(model.pricing, :currency, "USD")
    token_items = Enum.filter(items, &(&1.kind == :tokens))

    cost_fields =
      if currency == "USD" do
        %{
          input_cost:
            sum_items(token_items, [
              "token.input",
              "token.cache_read",
              "token.cache_write",
              "token.cache",
              "token.text_input_tokens",
              "token.image_input_tokens",
              "token.text_cache_read_tokens",
              "token.image_cache_read_tokens"
            ]),
          output_cost:
            sum_items(token_items, [
              "token.output",
              "token.reasoning",
              "token.image_output_tokens"
            ]),
          reasoning_cost: sum_items(token_items, ["token.reasoning"])
        }
      else
        %{}
      end

    Map.merge(totals, %{
      currency: currency,
      model: %{provider: model.provider, id: model.id},
      total: Float.round(totals.tokens + totals.tools + totals.images + totals.storage, 6),
      line_items: items
    })
    |> Map.merge(cost_fields)
  end

  defp sum_items(items, prefixes) do
    Enum.reduce(items, 0.0, fn item, acc ->
      if Enum.any?(prefixes, &String.starts_with?(item.component, &1)),
        do: Float.round(acc + item.cost, 6),
        else: acc
    end)
  end
end
