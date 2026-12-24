defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamSteps do
  @moduledoc false

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google.InteractionsAPI.Decoder
  alias ReqLLM.Providers.Google.InteractionsAPI.Helpers
  alias ReqLLM.StreamChunk

  @spec merge_started_step_entry(map() | nil, map()) :: map()
  def merge_started_step_entry(nil, step), do: init_stream_step_entry(step)

  def merge_started_step_entry(existing, step) when is_map(existing) and is_map(step) do
    started = init_stream_step_entry(step)
    effective_type = prefer_populated(started["type"], existing["type"])

    merged =
      Map.merge(started, existing, fn
        "_arg_chunks", _started_val, existing_val ->
          existing_val

        "_summary_chunks", _started_val, existing_val ->
          existing_val

        "_blocks_rev", started_val, existing_val ->
          coalesce_blocks_rev(existing_val ++ started_val)

        "signature", started_val, existing_val ->
          prefer_populated(existing_val, started_val)

        _k, started_val, existing_val ->
          prefer_populated(existing_val, started_val)
      end)

    merged
    |> Map.put("type", effective_type)
    |> drop_inferred_empty_summary(effective_type, existing, step)
  end

  defp coalesce_blocks_rev(blocks_rev) do
    blocks_rev
    |> Enum.reverse()
    |> Enum.reduce([], fn
      {:text_acc, rev_t2, []}, [{:text_acc, rev_t1, []} | rest] ->
        [{:text_acc, rev_t2 ++ rev_t1, []} | rest]

      block, acc ->
        [block | acc]
    end)
  end

  @spec merge_stopped_step_entry(map(), map()) :: map()
  def merge_stopped_step_entry(entry, step) when is_map(entry) and is_map(step) do
    effective_type = prefer_populated(step["type"], entry["type"])
    summary_chunks = Map.get(entry, "_summary_chunks", [])
    emitted_start_summary? = extract_thought_summary_text(entry["summary"]) != ""
    emitted_delta_summary? = extract_thought_summary_text(summary_chunks) != ""
    has_summary_deltas? = summary_chunks != []
    stop_summary = step["summary"]
    has_stop_summary? = is_list(stop_summary) and stop_summary != []

    summary_from_stop? =
      effective_type == "thought" and
        not emitted_start_summary? and
        not emitted_delta_summary? and
        has_stop_summary?

    merged =
      Map.merge(step, entry, fn
        "_arg_chunks", _step_val, entry_val ->
          entry_val

        "_summary_chunks", _step_val, entry_val ->
          if(effective_type == "thought" and has_stop_summary?, do: [], else: entry_val)

        "_blocks_rev", _step_val, entry_val ->
          entry_val

        "summary", step_val, entry_val ->
          cond do
            effective_type == "thought" and is_list(step_val) and step_val != [] ->
              step_val

            effective_type == "thought" and has_summary_deltas? ->
              entry_val

            true ->
              prefer_populated(entry_val, step_val)
          end

        "arguments", step_val, entry_val ->
          prefer_populated(entry_val, step_val)

        _k, step_val, entry_val ->
          prefer_populated(entry_val, step_val)
      end)
      |> Map.put("type", effective_type)
      |> drop_inferred_empty_summary(effective_type, entry, step)

    merged =
      if effective_type == "thought" and has_stop_summary? do
        Map.put(merged, "_summary_chunks", [])
      else
        merged
      end

    merged =
      if effective_type == "function_call" and is_map(step["arguments"]) do
        Map.put(merged, "_step_arguments", step["arguments"])
      else
        merged
      end

    merged =
      if effective_type == "model_output" and is_list(step["content"]) and
           has_meaningful_model_output_content?(step["content"]) do
        Map.put(merged, "_stop_content", step["content"])
      else
        merged
      end

    if summary_from_stop? do
      Map.put(merged, "_summary_from_stop?", true)
    else
      merged
    end
  end

  defp drop_inferred_empty_summary(merged, effective_type, entry, step)
       when effective_type != "thought" do
    if entry["summary"] == [] and not Map.has_key?(step, "summary") do
      Map.delete(merged, "summary")
    else
      merged
    end
  end

  defp drop_inferred_empty_summary(merged, _effective_type, _entry, _step), do: merged

  defp prefer_populated(val, fallback) when val in [nil, "", [], %{}], do: fallback

  defp prefer_populated(val, _fallback), do: val

  @spec init_stream_step_entry(map()) :: map()
  def init_stream_step_entry(%{"type" => "function_call"} = step) do
    step
    |> Map.put("_arg_chunks", [])
  end

  def init_stream_step_entry(%{"type" => "thought"} = step) do
    step
    |> Map.put_new("summary", [])
    |> Map.put("_summary_chunks", [])
  end

  def init_stream_step_entry(%{"type" => "model_output"} = step) do
    {normalized_rev, initial_blocks_rev} =
      step
      |> Map.get("content", [])
      |> List.wrap()
      |> Enum.reduce({[], []}, fn item, {content_acc, blocks_acc} ->
        case item do
          %{"type" => "text", "text" => text} = text_item when is_binary(text) ->
            anns = Map.get(text_item, "annotations", []) |> List.wrap()

            if text != "" or anns != [] do
              {[item | content_acc], [{:text_acc, [text], Enum.reverse(anns)} | blocks_acc]}
            else
              {content_acc, blocks_acc}
            end

          other ->
            {[other | content_acc], [{:item, other} | blocks_acc]}
        end
      end)

    step
    |> Map.put("content", Enum.reverse(normalized_rev))
    |> Map.put("_blocks_rev", initial_blocks_rev)
  end

  def init_stream_step_entry(step) when is_map(step), do: step

  @spec infer_step_type_from_delta(term()) :: String.t()
  def infer_step_type_from_delta(%{"type" => "text"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "text_annotation"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "image"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "audio"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "video"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "document"}), do: "model_output"

  def infer_step_type_from_delta(%{"type" => "thought_summary"}), do: "thought"

  def infer_step_type_from_delta(%{"type" => "thought_signature"}), do: "thought"

  def infer_step_type_from_delta(%{"type" => "arguments_delta"}), do: "function_call"

  def infer_step_type_from_delta(%{"type" => type}) when is_binary(type), do: type

  def infer_step_type_from_delta(_), do: "model_output"

  @spec apply_step_delta(map(), map(), non_neg_integer()) :: {[StreamChunk.t()], map()}
  def apply_step_delta(%{"type" => "text"} = delta, entry, _index) do
    text = delta["text"]
    anns = delta["annotations"]

    {text_chunks, entry} =
      if is_binary(text) and text != "" do
        {[StreamChunk.text(text)], push_model_output_text(entry, text)}
      else
        {[], entry}
      end

    {ann_chunks, entry} =
      if is_list(anns) and anns != [] do
        {[StreamChunk.meta(%{annotations: anns})], push_model_output_annotations(entry, anns)}
      else
        {[], entry}
      end

    {text_chunks ++ ann_chunks, entry}
  end

  def apply_step_delta(%{"type" => "text_annotation", "annotations" => anns}, entry, _index)
      when is_list(anns) do
    updated = push_model_output_annotations(entry, anns)
    chunks = if(anns != [], do: [StreamChunk.meta(%{annotations: anns})], else: [])
    {chunks, updated}
  end

  def apply_step_delta(%{"type" => "arguments_delta", "arguments" => fragment}, entry, _index)
      when is_binary(fragment) do
    updated = Map.update(entry, "_arg_chunks", [fragment], &[fragment | &1])
    {[], updated}
  end

  def apply_step_delta(%{"type" => "thought_summary", "content" => content}, entry, index)
      when is_map(content) do
    push_thought_summary_delta(content, entry, index)
  end

  def apply_step_delta(%{"type" => "thought_summary", "text" => text}, entry, index)
      when is_binary(text) do
    push_thought_summary_delta(%{"type" => "text", "text" => text}, entry, index)
  end

  def apply_step_delta(%{"type" => "thought_signature", "signature" => sig}, entry, _index)
      when is_binary(sig) do
    updated = Map.put(entry, "signature", sig)
    {[], updated}
  end

  def apply_step_delta(%{"type" => "image"} = delta, entry, _index) do
    part = Decoder.decode_media_content_part(:image, delta, "image/png")
    content_item = Map.delete(delta, "event_type")
    updated = push_model_output_item(entry, content_item)
    {[StreamChunk.content_part(part)], updated}
  end

  def apply_step_delta(%{"type" => type} = delta, entry, _index)
      when type in ["audio", "video", "document"] do
    part = Decoder.decode_media_content_part({:file, type}, delta, nil)
    content_item = Map.delete(delta, "event_type")
    updated = push_model_output_item(entry, content_item)
    {[StreamChunk.content_part(part)], updated}
  end

  @appendable_delta_keys ["output", "code", "stdout", "stderr", "text"]

  def apply_step_delta(delta, entry, _index) when is_map(delta) do
    merged =
      delta
      |> Map.drop(["type", "event_type"])
      |> then(&Map.merge(entry, &1, fn k, v1, v2 -> merge_delta_field(k, v1, v2) end))

    {[], merged}
  end

  defp push_thought_summary_delta(content, entry, index) do
    summary_text = content["text"] || ""

    cond do
      summary_text != "" ->
        meta = %{
          format: "google-interactions-v1",
          provider_data: %{"type" => "thought"},
          step_index: index
        }

        updated = Map.update(entry, "_summary_chunks", [content], &[content | &1])
        {[StreamChunk.thinking(summary_text, meta)], updated}

      Map.get(content, "type") in [nil, "text"] ->
        {[], entry}

      true ->
        updated = Map.update(entry, "_summary_chunks", [content], &[content | &1])
        {[], updated}
    end
  end

  defp push_model_output_text(entry, text) do
    Map.update(entry, "_blocks_rev", [{:text_acc, [text], []}], fn
      [{:text_acc, rev_texts, rev_anns} | rest] ->
        [{:text_acc, [text | rev_texts], rev_anns} | rest]

      blocks ->
        [{:text_acc, [text], []} | blocks]
    end)
  end

  defp push_model_output_annotations(entry, []), do: entry

  defp push_model_output_annotations(entry, anns) do
    Map.update(entry, "_blocks_rev", [{:text_acc, [], Enum.reverse(anns)}], fn
      [{:text_acc, rev_texts, rev_anns} | rest] ->
        [{:text_acc, rev_texts, Enum.reverse(anns, rev_anns)} | rest]

      blocks ->
        [{:text_acc, [], Enum.reverse(anns)} | blocks]
    end)
  end

  defp push_model_output_item(entry, item) do
    Map.update(entry, "_blocks_rev", [{:item, item}], &[{:item, item} | &1])
  end

  defp merge_delta_field(key, v1, v2) when is_binary(v1) and is_binary(v2) do
    if key in @appendable_delta_keys, do: v1 <> v2, else: v2
  end

  defp merge_delta_field(_key, v1, v2) when is_list(v1) and is_list(v2), do: v1 ++ v2

  defp merge_delta_field(_key, v1, v2) when is_map(v1) and is_map(v2) do
    Map.merge(v1, v2, fn nested_key, a, b -> merge_delta_field(nested_key, a, b) end)
  end

  defp merge_delta_field(_key, _v1, v2), do: v2

  @spec finalize_step_entry(map() | nil, non_neg_integer(), boolean(), String.t() | nil) ::
          {[StreamChunk.t()], map() | nil, map() | nil}
  def finalize_step_entry(nil, _index, _open?, _interaction_id), do: {[], nil, nil}

  def finalize_step_entry(%{"type" => type}, _index, _open?, _interaction_id)
      when type in ["user_input", "function_result"],
      do: {[], nil, nil}

  def finalize_step_entry(%{"type" => "thought"} = entry, index, _open?, _interaction_id) do
    sig = entry["signature"]

    summary =
      ((entry["summary"] || []) ++ Enum.reverse(Map.get(entry, "_summary_chunks", [])))
      |> coalesce_summary_items()

    clean =
      entry
      |> Map.put("summary", summary)
      |> Map.take(["type", "signature", "summary"])
      |> drop_empty_summary()

    summary_text =
      if Map.get(entry, "_summary_from_stop?") == true do
        extract_thought_summary_text(summary)
      else
        ""
      end

    has_sig? = is_binary(sig) and sig != ""

    chunks =
      if summary_text != "" or has_sig? do
        meta =
          %{
            format: "google-interactions-v1",
            provider_data: %{"type" => "thought"},
            step_index: index
          }
          |> Helpers.maybe_put_atom_key(:signature, if(has_sig?, do: sig))

        [StreamChunk.thinking(summary_text, meta)]
      else
        []
      end

    {chunks, clean, nil}
  end

  def finalize_step_entry(%{"type" => "model_output"} = entry, _index, _open?, _interaction_id) do
    blocks_rev = Map.get(entry, "_blocks_rev", [])

    if blocks_rev == [] do
      fallback_content = List.wrap(entry["content"])
      chunks = Enum.flat_map(fallback_content, &Decoder.decode_model_output_content_item/1)

      step =
        %{"type" => "model_output", "content" => fallback_content}
        |> Helpers.maybe_put_string("signature", entry["signature"])

      {chunks, step, nil}
    else
      blocks_content = materialize_model_output_blocks(blocks_rev)

      {chunks, content} =
        case entry["_stop_content"] do
          stop_content when is_list(stop_content) and stop_content != [] ->
            reconcile_model_output_with_stop(blocks_content, stop_content)

          _ ->
            {[], blocks_content}
        end

      step =
        %{"type" => "model_output", "content" => content}
        |> Helpers.maybe_put_string("signature", entry["signature"])

      {chunks, step, nil}
    end
  end

  def finalize_step_entry(%{"type" => "function_call"}, _index, true, _interaction_id),
    do: {[], nil, nil}

  def finalize_step_entry(%{"type" => "function_call"} = entry, index, false, interaction_id) do
    case entry["name"] do
      name when is_binary(name) and name != "" ->
        raw_args = entry |> Map.get("_arg_chunks", []) |> Enum.reverse() |> IO.iodata_to_binary()
        raw_id = entry["id"]

        call_id =
          if Helpers.non_empty_binary?(raw_id),
            do: raw_id,
            else: Decoder.fallback_call_id(interaction_id, index)

        args_result =
          case raw_args do
            "" ->
              {:ok, entry["arguments"] || %{}}

            json ->
              case decode_tool_call_arguments(json) do
                {:ok, args} ->
                  {:ok, args}

                {:error, :invalid_json} ->
                  case Map.fetch(entry, "_step_arguments") do
                    {:ok, %{} = step_args} -> {:ok, step_args}
                    _ -> {:error, :invalid_json}
                  end
              end
          end

        case args_result do
          {:ok, args} ->
            sig = entry["signature"]

            step =
              %{
                "type" => "function_call",
                "id" => call_id,
                "name" => name,
                "arguments" => args
              }
              |> Helpers.maybe_put_string("signature", sig)

            meta =
              %{id: call_id, index: index}
              |> Helpers.maybe_put_atom_key(
                :signature,
                if(Helpers.non_empty_binary?(sig), do: sig)
              )

            chunk = StreamChunk.tool_call(name, args, meta)
            {[chunk], step, nil}

          {:error, :invalid_json} ->
            {[], nil, nil}
        end

      _ ->
        {[], nil, nil}
    end
  end

  def finalize_step_entry(%{"type" => _step_type} = entry, _index, _open?, _interaction_id) do
    clean =
      Map.drop(entry, [
        "_text_chunks",
        "_annotations",
        "_arg_chunks",
        "_step_arguments",
        "_summary_chunks",
        "_summary_from_stop?",
        "_content_chunks",
        "_stop_content",
        "_blocks_rev"
      ])

    part = ContentPart.provider_block(:google, clean, %{api: :interactions})
    {[StreamChunk.content_part(part)], clean, Decoder.summarize_builtin_step(clean)}
  end

  defp materialize_model_output_blocks(blocks_rev) do
    blocks_rev
    |> Enum.reverse()
    |> Enum.flat_map(fn
      {:text_acc, rev_texts, rev_anns} ->
        text = rev_texts |> Enum.reverse() |> IO.iodata_to_binary()
        anns = Enum.reverse(rev_anns)

        if text != "" or anns != [] do
          item = %{"type" => "text", "text" => text}
          item = if(anns != [], do: Map.put(item, "annotations", anns), else: item)
          [item]
        else
          []
        end

      {:item, item} ->
        [item]
    end)
  end

  defp reconcile_model_output_with_stop(blocks_content, stop_content) do
    emitted_text = model_output_text(blocks_content)
    stop_text = model_output_text(stop_content)
    emitted_anns = model_output_annotations(blocks_content)
    stop_anns = model_output_annotations(stop_content)
    emitted_items = Enum.reject(blocks_content, &(Map.get(&1, "type") == "text"))
    stop_items = Enum.reject(stop_content, &(Map.get(&1, "type") == "text"))

    text_chunks =
      cond do
        stop_text != "" and String.starts_with?(stop_text, emitted_text) ->
          suffix = String.replace_prefix(stop_text, emitted_text, "")
          if(suffix != "", do: [StreamChunk.text(suffix)], else: [])

        emitted_text == "" and stop_text != "" ->
          [StreamChunk.text(stop_text)]

        true ->
          []
      end

    new_anns = trailing_new_items(stop_anns, emitted_anns, &(&1 == &2))
    ann_chunks = if(new_anns != [], do: [StreamChunk.meta(%{annotations: new_anns})], else: [])

    new_items = trailing_new_items(stop_items, emitted_items, &same_model_output_item?/2)
    item_chunks = Enum.flat_map(new_items, &Decoder.decode_model_output_content_item/1)

    final_content =
      cond do
        stop_text != "" ->
          if emitted_items != [] and stop_items == [] do
            emitted_items ++ stop_content
          else
            stop_content
          end

        emitted_text == "" and stop_items != [] ->
          stop_content

        true ->
          blocks_content
          |> attach_trailing_annotations(new_anns)
          |> Kernel.++(new_items)
      end

    {text_chunks ++ ann_chunks ++ item_chunks, final_content}
  end

  defp has_meaningful_model_output_content?(content) when is_list(content) do
    Enum.any?(content, fn
      %{"type" => "text", "text" => text} = item when is_binary(text) ->
        text != "" or List.wrap(Map.get(item, "annotations")) != []

      %{} ->
        true

      _ ->
        false
    end)
  end

  defp model_output_text(items) do
    Enum.map_join(items, "", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp model_output_annotations(items) do
    Enum.flat_map(items, &List.wrap(Map.get(&1, "annotations")))
  end

  defp trailing_new_items(stop_list, [], _eq_fn), do: stop_list

  defp trailing_new_items([], _emitted_list, _eq_fn), do: []

  defp trailing_new_items(stop_list, emitted_list, eq_fn) do
    if prefix_match?(stop_list, emitted_list, eq_fn) do
      Enum.drop(stop_list, length(emitted_list))
    else
      Enum.reject(stop_list, fn s -> Enum.any?(emitted_list, &eq_fn.(s, &1)) end)
    end
  end

  defp prefix_match?(_stop_list, [], _eq_fn), do: true

  defp prefix_match?([], _emitted_list, _eq_fn), do: false

  defp prefix_match?([s | s_rest], [e | e_rest], eq_fn) do
    eq_fn.(s, e) and prefix_match?(s_rest, e_rest, eq_fn)
  end

  defp same_model_output_item?(a, b) when a == b, do: true

  defp same_model_output_item?(%{"type" => t} = a, %{"type" => t} = b) do
    id_a = item_identity(a)
    id_a != nil and id_a == item_identity(b)
  end

  defp same_model_output_item?(_a, _b), do: false

  defp item_identity(item) do
    Enum.find_value(["id", "uri", "data"], fn key ->
      val = Map.get(item, key)
      if is_binary(val) and val != "", do: {key, val}
    end)
  end

  defp attach_trailing_annotations(blocks_content, []), do: blocks_content

  defp attach_trailing_annotations(blocks_content, new_anns) do
    {updated, attached?} =
      blocks_content
      |> Enum.reverse()
      |> Enum.reduce({[], false}, fn
        %{"type" => "text"} = item, {acc, false} ->
          updated_item = Map.update(item, "annotations", new_anns, &(&1 ++ new_anns))
          {[updated_item | acc], true}

        item, {acc, attached?} ->
          {[item | acc], attached?}
      end)

    if attached? do
      updated
    else
      updated ++ [%{"type" => "text", "text" => "", "annotations" => new_anns}]
    end
  end

  @spec extract_thought_summary_text(term()) :: String.t()
  def extract_thought_summary_text(summary) do
    summary
    |> List.wrap()
    |> Enum.map_join("", fn
      %{"type" => "text", "text" => t} when is_binary(t) -> t
      %{"text" => t} when is_binary(t) -> t
      _ -> ""
    end)
  end

  defp coalesce_summary_items(items) when is_list(items) do
    items
    |> Enum.reduce([], fn
      %{"type" => "text", "text" => t2} = item, [%{"type" => "text", "text" => t1} = prev | rest]
      when is_binary(t1) and is_binary(t2) and map_size(item) == 2 and map_size(prev) == 2 ->
        [%{prev | "text" => t1 <> t2} | rest]

      %{"type" => "text", "text" => ""}, acc ->
        acc

      %{"text" => t2} = item, [%{"text" => t1} = prev | rest]
      when not is_map_key(item, "type") and not is_map_key(prev, "type") and is_binary(t1) and
             is_binary(t2) and map_size(item) == 1 and map_size(prev) == 1 ->
        [%{prev | "text" => t1 <> t2} | rest]

      %{"text" => ""}, acc ->
        acc

      item, acc ->
        [item | acc]
    end)
    |> Enum.reverse()
  end

  defp decode_tool_call_arguments(json) do
    case ReqLLM.JSON.decode(json, json_repair: false) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  defp drop_empty_summary(%{"summary" => []} = step), do: Map.delete(step, "summary")

  defp drop_empty_summary(step), do: step
end
