defmodule ReqLLM.Release1x do
  @moduledoc """
  One release after v1.33.0 needs a filtered GitOps log. The three changes
  below never shipped. Keep the same log for the version and the changelog.
  """
  alias GitOps.{Changelog, Commit, Config, VersionReplace}
  alias GitOps.Git, as: Repo

  @restored "53fb4aadc54eee9dc50e16e2ce5bec0960a0a7f4"
  @reverted ~w(
    cb8133474be243bd7ed4966a56ca84376fc333cb
    d041c2b4113f6dcae9eed6d0ccdea68dc2fe5ed5
    3d8f00f08bfd1e52e3c0de58dc1dd2917f161f11
  )

  def effective_log("v1.33.0", log) do
    if Enum.any?(log, &(&1.hash == @restored)) do
      Enum.reject(log, &(&1.hash in @reverted))
    else
      log
    end
  end

  def effective_log(_, log), do: log

  def run(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [dry_run: :boolean, yes: :boolean, override: :string],
        aliases: [d: :dry_run, y: :yes, o: :override]
      )

    repo = Git.new(Config.repository_path())
    current = Mix.Project.config()[:version]
    tag = "v" <> current

    unless GitOps.Version.last_valid_non_rc_version(Repo.tags(repo), "v") == tag do
      Mix.raise("Expected #{tag} as the latest release. Fetch the full history and tags.")
    end

    types = Config.types()
    log = effective_log(tag, Repo.get_commit_info(repo, tag))
    commits = Enum.flat_map(log, &parse(&1, types))

    if Enum.any?(commits, &Commit.breaking?/1) do
      Mix.raise("Resolve the remaining breaking changes before preparing a 1.x release.")
    end

    "v" <> proposed = GitOps.Version.determine_new_version(current, "v", commits, tag, [])
    version = opts[:override] || proposed

    unless Version.match?(version, ">= #{proposed} and < 2.0.0-0") do
      Mix.raise("Expected a 1.x version of at least #{proposed}, got #{version}")
    end

    next = "v" <> version
    if Repo.tag_exists?(repo, next), do: Mix.raise("Tag #{next} already exists.")

    path = Config.changelog_file()
    [file] = Config.managed_files()
    {:ok, _} = VersionReplace.render(file, File.read!("mix.exs"), current, version)
    Mix.shell().info("Your new version is: #{version}")
    entry = Changelog.write(path, commits, current, next, dry_run: true)
    Mix.shell().info(entry)

    if !opts[:dry_run] and (opts[:yes] || Mix.shell().yes?("Commit and tag #{next}?")) do
      unless System.cmd("git", ["status", "--porcelain", "--untracked-files=no"]) == {"", 0} do
        Mix.raise("Release preparation requires a clean checkout.")
      end

      VersionReplace.update_managed_file(file, current, version)
      Changelog.write(path, commits, current, next)
      Repo.commit!(repo, ["-m", "chore: release version #{next}", "--", "mix.exs", path])
      Repo.tag!(repo, ["-a", next, "-m", "release #{next}\n\n" <> entry])
    end
  end

  defp parse(commit, types) do
    author = {commit.author_name, commit.author_email}

    case Commit.parse(%{text: commit.message, hash: commit.hash, author_info: author}) do
      {:ok, entries} ->
        Enum.filter(entries, &Map.has_key?(types, String.downcase(&1.type)))

      :error ->
        []
    end
  end
end
