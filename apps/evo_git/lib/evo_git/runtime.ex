defmodule EvoGit.Runtime do
  @moduledoc """
  Coordinates the Genesis and Evolution stages.
  """

  alias EvoGit.Adapters.Git
  alias EvoGit.Runtime.Helpers
  require Logger

  @doc """
  Ensures a Git repository exists at the given path.
  If not, initializes one, stages all existing files, and creates an initial commit.
  A `.gitignore` is written to exclude `/.genesis` worktrees.

  A path inside the VCT FRAMEWORK tree (`EvoGit.VCT.root_dir/0`, its ancestors
  and `<vct root>/.genesis` outside `workers/`) is REFUSED with
  `{:error, {:workspace_point_requires_admission, path}}`: a `vct:///…` point is
  admitted into an ordinary repo path (or a VCT worktree) BEFORE this function
  runs, so initializing a repository here would only corrupt the framework tree.
  """
  def ensure_repo(repo_path) do
    # UNC / network-share roots are unsupported for worktree-based tasks —
    # raise the actionable diagnostic BEFORE any mkdir/git-init (covers
    # genesis/evolution/skill_extraction, which all call this with the
    # safe_expand'd :repo_path).
    Helpers.validate_repo_path!(repo_path)

    if EvoGit.AgentScheduler.WorkspaceWorktree.framework_root?(repo_path) do
      Logger.error(
        "Refusing to initialize a git repository inside the VCT framework tree: #{repo_path}"
      )

      {:error, {:workspace_point_requires_admission, repo_path}}
    else
      initialize_or_keep_repo(repo_path)
    end
  end

  # Initializes the repository only when it is not one already; every other path
  # keeps the pre-existing return contract (`:ok` or the git error tuple).
  defp initialize_or_keep_repo(repo_path) do
    if File.dir?(Path.join(repo_path, ".git")) do
      :ok
    else
      Logger.info("Initializing Git repository at #{repo_path}...")
      File.mkdir_p!(repo_path)
      Git.init(repo_path)

      # Create .gitignore to ignore .genesis worktrees
      gitignore_path = Path.join(repo_path, ".gitignore")
      File.write!(gitignore_path, "/.genesis\n")
      Git.add(repo_path)

      case Git.commit(repo_path, "Initial commit") do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end
end
