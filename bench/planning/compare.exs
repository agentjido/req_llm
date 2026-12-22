defmodule PlanningCompare do
  def main([before_path, after_path]) do
    {before_meta, base} = read(before_path)
    {after_meta, head} = read(after_path)
    labels = base |> Map.keys() |> Enum.filter(&Map.has_key?(head, &1)) |> Enum.sort()

    IO.puts("# Planning baseline comparison")
    IO.puts("before: #{before_path}")
    IO.puts("after: #{after_path}")
    print_manifest(before_meta, after_meta)
    print_capture("before", before_meta, base)
    print_capture("after", after_meta, head)
    print_counts(labels, base, head)
    print_totals(labels, base, head)
    print_whole_request(labels, base, head)
    print_spans(labels, base, head)
    print_lifecycle(labels, base, head)
    print_missing(base, head)
  end

  defp read(path) do
    %{"meta" => meta, "cases" => cases} = path |> File.read!() |> Jason.decode!()
    {meta, Map.new(cases, &{&1["label"], &1})}
  end

  defp print_manifest(before_meta, after_meta) do
    if before_meta["frozen_sha256"] != after_meta["frozen_sha256"] do
      IO.puts(
        "\nWARNING: the frozen counter definitions differ; the comparison is not like with like"
      )
    end

    if before_meta["boundaries_sha256"] != after_meta["boundaries_sha256"] do
      IO.puts(
        "\nWARNING: the timing boundaries differ; compare only pre_transport and end_to_end"
      )
    end

    if before_meta["manifest_sha256"] != after_meta["manifest_sha256"] do
      IO.puts("\nsuccessors: #{inspect(after_meta["successors"])}")
      IO.puts("retired: #{inspect(after_meta["retired"])}")
    end
  end

  defp print_capture(side, %{"whole_request_capture" => "await_exit"} = meta, cases) do
    for key <- [
          "delay_completion_ms",
          "delay_warmup_ms",
          "preceding_work_ms",
          "extra_other_calls"
        ],
        meta[key] do
      IO.puts(
        "\nWARNING: #{side} is a PLAN_#{String.upcase(key)}=#{meta[key]} control run, not a baseline"
      )
    end

    if Enum.any?(cases, fn {_label, c} -> not Map.has_key?(c, "drain") end) do
      IO.puts(
        "\nWARNING: #{side} records capture completeness but not whether earlier work was drained or whether named counts disagreed; " <>
          "its counts may include work left by earlier runs"
      )
    end

    warn_cases(
      side,
      cases,
      &(not get_in(&1, ["whole_request_capture", "complete"])),
      "whole-request capture is incomplete; their whole-request counts are not comparable"
    )

    warn_cases(
      side,
      cases,
      &(get_in(&1, ["drain", "complete"]) == false),
      "earlier work was not drained before a counted pass; their counts are not comparable"
    )

    warn_cases(
      side,
      cases,
      fn c ->
        Enum.any?(
          ["whole_request", "pre_transport"],
          &((get_in(c, ["named_count_agreement", &1, "distinct"]) || 1) > 1)
        )
      end,
      "named counts disagreed between passes, even if two later passes agreed"
    )

    warn_cases(
      side,
      cases,
      &((get_in(&1, ["other_count_agreement", "distinct"]) || 1) > 1),
      "other (non-delivery) counts differed between complete, drained passes; read them as ranges"
    )
  end

  defp print_capture(side, _meta, _cases) do
    IO.puts(
      "\nWARNING: #{side} closed the whole-request window 50 ms after the call and records no completeness; " <>
        "its whole-request counts are comparable only where that capture was complete, which the file cannot show"
    )
  end

  defp warn_cases(side, cases, pred, message) do
    labels = for {label, c} <- cases, pred.(c), do: label

    if labels != [] do
      IO.puts("\nWARNING: #{side}: #{Enum.join(Enum.sort(labels), ", ")}: #{message}")
    end
  end

  defp print_counts(labels, base, head) do
    IO.puts(
      "\n| Case | Group | Pre-transport | Whole request | Frozen, whole | Successors, whole |"
    )

    IO.puts("| --- | --- | --- | --- | --- | --- |")

    for label <- labels,
        {b, a} <- Enum.zip(base[label]["groups"], head[label]["groups"]) do
      IO.puts(
        "| #{label} | #{b["group"]} | #{delta(b["pre_transport"], a["pre_transport"])} | " <>
          "#{delta(b["whole"], a["whole"])} | #{delta(b["frozen"], a["frozen"])} | " <>
          "#{delta(b["successors"], a["successors"])} |"
      )
    end
  end

  defp print_totals(labels, base, head) do
    IO.puts(
      "\n| Case | Production calls, pre-transport | Production calls, whole | " <>
        "Pre-transport median us | Plan built median us | End-to-end median us |"
    )

    IO.puts("| --- | --- | --- | --- | --- | --- |")

    for label <- labels do
      b = base[label]
      a = head[label]
      bp = b["production_calls"]
      ap = a["production_calls"]

      IO.puts(
        "| #{label} | #{delta(bp["pre_transport_min"], ap["pre_transport_min"])} | " <>
          "#{delta(bp["whole_request"], ap["whole_request"])} | " <>
          "#{delta(median(b, "pre_transport"), median(a, "pre_transport"))} " <>
          "#{percent(median(b, "pre_transport"), median(a, "pre_transport"))} | " <>
          "#{delta(median(b, "plan_built"), median(a, "plan_built"))} | " <>
          "#{delta(median(b, "end_to_end"), median(a, "end_to_end"))} |"
      )
    end
  end

  defp print_whole_request(labels, base, head) do
    IO.puts("\n| Case | Production calls, whole, range | Stream delivery, range | Other, range |")

    IO.puts("| --- | --- | --- | --- |")

    for label <- labels do
      bp = base[label]["production_calls"]
      ap = head[label]["production_calls"]

      cells =
        for key <- ["whole_request", "stream_delivery", "excluding_stream_delivery"],
            do: "#{range(bp, key)} -> #{range(ap, key)}"

      IO.puts("| #{label} | #{Enum.join(cells, " | ")} |")
    end
  end

  defp range(p, key) do
    case {p["#{key}_min"], p["#{key}_max"]} do
      {nil, _} -> "n/a"
      {n, n} -> "#{n}"
      {lo, hi} -> "#{lo}..#{hi}"
    end
  end

  defp print_spans(labels, base, head) do
    IO.puts(
      "\n| Case | Provider prepare median us | Stream start median us | " <>
        "Provider attach median us | Core median us |"
    )

    IO.puts("| --- | --- | --- | --- | --- |")

    for label <- labels do
      b = base[label]
      a = head[label]

      cells =
        for key <- ["provider_prepare", "stream_start", "provider_attach", "core"],
            do: delta(median(b, key), median(a, key))

      IO.puts("| #{label} | #{Enum.join(cells, " | ")} |")
    end
  end

  defp print_lifecycle(labels, base, head) do
    rows =
      for label <- labels,
          b = base[label]["lifecycle"],
          a = head[label]["lifecycle"],
          variant <- ["early_exit", "cancel", "owner_kill", "owner_return"],
          do: {label, variant, b[variant], a[variant]}

    if rows == [] do
      IO.puts("\nstream lifecycle: n/a (one of the files predates it)")
    else
      IO.puts(
        "\n| Case | Lifecycle | Other calls, range | Stream delivery, range | " <>
          "Transport release median us | Unreleased |"
      )

      IO.puts("| --- | --- | --- | --- | --- | --- |")

      for {label, variant, b, a} <- rows do
        bp = b["production_calls"]
        ap = a["production_calls"]

        IO.puts(
          "| #{label} | #{variant} | " <>
            "#{range(bp, "excluding_stream_delivery")} -> #{range(ap, "excluding_stream_delivery")} | " <>
            "#{range(bp, "stream_delivery")} -> #{range(ap, "stream_delivery")} | " <>
            "#{delta(release(b), release(a))} | " <>
            "#{unreleased(b)} -> #{unreleased(a)} |"
        )
      end
    end
  end

  defp release(l), do: get_in(l, ["timing_us", "transport_release", "median"])
  defp unreleased(l), do: l["transport_unreleased"] + l["handle_unreleased"]

  defp print_missing(base, head) do
    only_before = Map.keys(base) -- Map.keys(head)
    only_after = Map.keys(head) -- Map.keys(base)
    if only_before != [], do: IO.puts("\nonly in before: #{Enum.join(only_before, ", ")}")
    if only_after != [], do: IO.puts("\nonly in after: #{Enum.join(only_after, ", ")}")
  end

  defp median(c, key), do: get_in(c, ["timing_us", key, "median"])

  defp delta(nil, _), do: "n/a"
  defp delta(_, nil), do: "n/a"
  defp delta(a, b), do: "#{a} -> #{b} (#{sign(b - a)}#{b - a})"

  defp percent(nil, _), do: ""
  defp percent(_, nil), do: ""
  defp percent(0, _), do: ""
  defp percent(a, b), do: "#{sign(b - a)}#{Float.round((b - a) / a * 100, 1)}%"

  defp sign(n) when n >= 0, do: "+"
  defp sign(_), do: ""
end

PlanningCompare.main(System.argv())
