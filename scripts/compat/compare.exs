defmodule Compare do
  @expected %{"decoder" => {2704, 2656}, "public" => {458, 455}}
  @objects ~w(gemini_2_0_flash gemini_2_0_flash_lite gemini_2_5_flash gemini_2_5_flash_preview_05_20 gemini_2_5_pro gemini_flash_latest)
  @fixed Enum.map(@objects, &"google/#{&1}/object_streaming.json")

  def run([mode | paths]) do
    [tag, main, candidate] = Enum.map(paths, &(File.read!(&1) |> Jason.decode!()))
    compare(mode, tag, main, candidate)
  end

  defp compare("loopback", tag, main, candidate) do
    64 = map_size(tag)
    64 = map_size(main)
    64 = map_size(candidate)

    errors =
      for {name, reference} <- tag,
          headers = if(String.ends_with?(name, "/v1"), do: 1, else: 0),
          reference["custom_headers"] != headers or Map.has_key?(reference["response"], "error") or
            reference != main[name] or reference != candidate[name],
          do: name

    Enum.each(errors, &IO.puts(:stderr, "HTTP mismatch in #{&1}"))
    IO.puts("Checked 64 loopback requests per build.")
    length(errors)
  end

  defp compare("probe", tag, main, candidate) do
    for {suite, {total, responses}} <- @expected do
      baseline = Map.fetch!(main, suite)
      release = Map.fetch!(tag, suite)
      current = Map.fetch!(candidate, suite)
      ^total = map_size(baseline)

      for reference <- [release, baseline] do
        ^responses = Enum.count(reference, fn {_, v} -> v["result"] == "response" end)
      end

      paths = Map.keys(baseline) |> Enum.sort()
      ^paths = Enum.sort(Map.keys(release))
      ^paths = Enum.sort(Map.keys(current))

      changed_on_main = Enum.count(paths, fn path -> release[path] != baseline[path] end)

      IO.puts(
        "#{suite} — #{total} inputs, #{responses} baseline responses, #{changed_on_main} changed between V1 tag and main"
      )

      differences =
        for path <- paths,
            expected = baseline[path],
            actual = current[path],
            not equivalent?(suite, path, expected, actual) do
          fields =
            Map.keys(Map.merge(expected, actual))
            |> Enum.filter(&(Map.fetch(expected, &1) != Map.fetch(actual, &1)))

          IO.puts(:stderr, "#{suite} #{path} — #{Enum.join(fields, ", ")}")
          path
        end

      length(differences)
    end
    |> Enum.sum()
  end

  defp equivalent?("public", path, old, new) when path in @fixed do
    with %{"result" => "response", "tool_values" => [value, value]} <- old,
         %{"result" => "response", "tool_values" => [^value], "tool_ids" => [id]} <- new,
         true <- is_binary(id) and id != empty_id() do
      Map.drop(old, ["tool_values", "tool_ids"]) == Map.drop(new, ["tool_values", "tool_ids"])
    else
      _ -> false
    end
  end

  defp equivalent?(_, _, old, new), do: old == new

  defp empty_id, do: Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(nil)))
end

case Compare.run(System.argv()) do
  0 ->
    IO.puts("No unexplained differences.")

  count ->
    IO.puts(:stderr, "#{count} unexplained differences")
    System.halt(1)
end
