defmodule ReqLLM.CoverageComparison do
  @moduledoc """
  Compare ExCoveralls JSON reports from two test runs on the same library.
  Run with MIX_ENV=test mix run --no-start maintainer/compare_coverage.exs OLD NEW.
  """

  def read(path) do
    files = path |> File.read!() |> Jason.decode!() |> Map.fetch!("source_files")

    sources =
      for %{"name" => "lib/" <> _ = name, "source" => source} <- files, into: %{} do
        {name, source}
      end

    lines =
      for %{"name" => name, "coverage" => coverage} <- files,
          Map.has_key?(sources, name),
          {count, line} <- Enum.with_index(coverage, 1),
          is_integer(count),
          into: %{} do
        {{name, line}, count > 0}
      end

    if map_size(lines) == 0, do: Mix.raise("No library lines in #{path}")

    hits = for {line, true} <- lines, into: MapSet.new(), do: line
    IO.puts("#{path} covered #{MapSet.size(hits)} of #{map_size(lines)} library lines")
    {sources, MapSet.new(Map.keys(lines)), hits}
  end

  def compare(before_path, after_path) do
    {sources, lines, before_hits} = read(before_path)
    {new_sources, new_lines, after_hits} = read(after_path)

    if sources != new_sources or lines != new_lines do
      Mix.raise("Library sources or executable lines changed. Compare on the same build.")
    end

    lost = MapSet.difference(before_hits, after_hits)
    gained = MapSet.difference(after_hits, before_hits)

    for {label, changes} <- [{"lost", lost}, {"gained", gained}],
        {file, line} <- Enum.sort(changes) do
      IO.puts("#{label} #{file}:#{line}")
    end

    if MapSet.size(lost) > 0, do: Mix.raise("Investigate the lost lines before proceeding")
  end
end

case System.argv() do
  [before_path, after_path] -> ReqLLM.CoverageComparison.compare(before_path, after_path)
  _ -> Mix.raise("Expected two ExCoveralls JSON report paths")
end
