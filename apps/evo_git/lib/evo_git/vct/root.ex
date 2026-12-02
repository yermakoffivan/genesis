defmodule EvoGit.VCT.Root do
  @moduledoc """
  Internal helper of `EvoGit.VCT` for the VCT ROOT REPOSITORY.

  `ensure/1` makes `<data_dir>/vct` a real git repository and keeps a root
  `.gitignore` so the materialized symlinks never become tracked content. It is
  ALWAYS best effort: every step logs at most one warning and `ensure/1` always
  returns `:ok` and never raises, so it can never fail boot or a mutation. The
  link table stays authoritative — the root repository is only a derived mirror.

  The root `.gitignore` ignores the link targets themselves, every member symlink
  inside a workspace directory (while each workspace's own `CONTEXT.md` stays
  tracked), temporary files, and `.genesis/`.
  """

  require Logger

  alias EvoGit.Adapters.Git

  # ORDER MATTERS: the `!workspaces/*/CONTEXT.md` negation must come AFTER
  # `workspaces/*/*`, because a later gitignore pattern wins — it un-ignores the
  # workspace's OWN context file, the only committed content of a workspace
  # directory, while every member symlink stays ignored.
  @gitignore_entries [
    "# link targets are machine-local; only CONTEXT.md files are tracked",
    "projects/",
    "genesis-source",
    "workspaces/*/*",
    "!workspaces/*/CONTEXT.md",
    "*.tmp",
    "*.tmp.*",
    ".genesis/"
  ]

  @doc """
  Returns the process-free default VCT root: `<data_dir>/vct`.

  `:data_dir` is read from the application environment (the test seam) and
  falls back to `EvoGit.Platform.data_dir/0`.
  """
  @spec default_dir() :: String.t()
  def default_dir do
    data_dir = Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())
    Path.join(data_dir, "vct")
  end

  @doc """
  Ensures `vct_dir` exists, is a git repository, and has the VCT `.gitignore`.

  Idempotent and TOTAL: returns `:ok` in every case and never raises. A
  `.git` DIRECTORY or a `.git` gitfile (a worktree/submodule) is accepted
  as-is; a broken `.git` logs one warning and still returns `:ok`.
  """
  @spec ensure(String.t()) :: :ok
  def ensure(vct_dir) when is_binary(vct_dir) do
    case File.mkdir_p(vct_dir) do
      :ok ->
        ensure_repository(vct_dir)
        ensure_gitignore(vct_dir)

      {:error, reason} ->
        warn("cannot create root directory #{vct_dir}: #{inspect(reason)}")
    end

    :ok
  end

  def ensure(_vct_dir), do: :ok

  @doc """
  Creates or EXTENDS `<vct_dir>/.gitignore` idempotently.

  Every existing user line is preserved byte-for-byte; only the entries that
  are missing (compared line-wise after trimming) are appended. I/O failures
  log one warning and still return `:ok`.
  """
  @spec ensure_gitignore(String.t()) :: :ok
  def ensure_gitignore(vct_dir) when is_binary(vct_dir) do
    path = Path.join(vct_dir, ".gitignore")

    case File.read(path) do
      {:ok, content} ->
        case missing_entries(content) do
          [] -> :ok
          missing -> write_gitignore(path, content, missing)
        end

      {:error, :enoent} ->
        write_gitignore(path, "", @gitignore_entries)

      {:error, reason} ->
        warn("cannot read #{path}: #{inspect(reason)}")
        :ok
    end
  end

  def ensure_gitignore(_vct_dir), do: :ok

  ## Repository

  defp ensure_repository(vct_dir) do
    git_path = Path.join(vct_dir, ".git")

    case File.lstat(git_path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> init_repository(vct_dir)
      {:ok, %File.Stat{type: type}} -> warn_broken_git(git_path, inspect(type))
      {:error, reason} -> warn_broken_git(git_path, inspect(reason))
    end
  end

  defp init_repository(vct_dir) do
    case Git.init(vct_dir) do
      {:ok, _output} -> :ok
      {:error, reason} -> warn("git init failed in #{vct_dir}: #{inspect(reason)}")
    end

    :ok
  end

  defp warn_broken_git(git_path, detail) do
    warn("ignoring broken #{git_path}: #{detail}")
    :ok
  end

  ## Gitignore

  defp missing_entries(content) do
    present =
      content
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> MapSet.new()

    Enum.reject(@gitignore_entries, &MapSet.member?(present, &1))
  end

  defp write_gitignore(path, content, entries) do
    body =
      cond do
        content == "" -> ""
        String.ends_with?(content, "\n") -> content
        true -> content <> "\n"
      end

    case File.write(path, body <> Enum.join(entries, "\n") <> "\n") do
      :ok -> :ok
      {:error, reason} -> warn("cannot write #{path}: #{inspect(reason)}")
    end
  end

  defp warn(message), do: Logger.warning("VCT: " <> message)
end
