defmodule EvoGit.Runtime.Workspace.ContextCommit do
  @moduledoc """
  The ONE git write of a WORKSPACE run: the best-effort VCT-root context commit
  (`docs/workspace-model.md` §3).

  A workspace run's code lives in its MEMBERS' worktrees and is committed there
  by the agent pipeline; the workspace's own auditable artefact is its
  `CONTEXT.md`. After a successful run this module stages ONLY
  `<workspace physical dir>/CONTEXT.md` and commits it in the VCT root
  repository — through `EvoGit.Adapters.Git` from Elixir, never through the
  agent's sandbox (the agent cannot write `.git`). The member symlinks below the
  workspace directory stay untracked because their targets are machine-local,
  and a workspace without a `CONTEXT.md` performs no git operation at all.

  An empty commit (nothing changed) records `nil`, and ANY git failure is logged
  without failing the task: a VCT context commit NEVER fails a run.
  """

  require Logger

  alias EvoGit.Adapters.Git

  @vct_short_sha_length 12
  @context_file_name "CONTEXT.md"

  @doc """
  Commits the workspace's own `CONTEXT.md` in the VCT root repository, best
  effort.

  `workspace_path` is the workspace's physical (materialized) directory;
  `point` is its canonical `vct:///workspaces/<slug>` point. `opts[:vct_root]`
  overrides the resolved VCT root (a test seam); production always uses
  `EvoGit.VCT.root_dir/0`.

  Returns the abbreviated commit SHA, or `nil` when there is nothing to commit
  (the workspace's context did not change or it has none), when the physical
  directory is not under the VCT root, when `point` is not a workspace point, or
  when any git step fails.
  """
  @spec commit(String.t() | nil, String.t() | nil, keyword()) :: String.t() | nil
  def commit(point, workspace_path, opts \\ []) do
    vct_root = Keyword.get(opts, :vct_root) || EvoGit.VCT.root_dir()

    with true <- EvoGit.VCT.workspace_point?(point),
         true <- is_binary(vct_root),
         rel when is_binary(rel) <- relative_node_path(workspace_path, vct_root),
         file_rel = rel <> "/" <> @context_file_name,
         true <- File.regular?(Path.join(vct_root, file_rel)) do
      commit_node(vct_root, file_rel, point)
    else
      _ -> nil
    end
  end

  # The workspace's physical directory must live UNDER the VCT root; a path
  # outside it (or the root itself, ".") is not a node this tree tracks.
  defp relative_node_path(workspace_path, vct_root)
       when is_binary(workspace_path) and is_binary(vct_root) do
    rel =
      workspace_path
      |> Path.relative_to(vct_root)
      |> EvoGit.Platform.normalize_separators()

    cond do
      rel in [".", ""] -> nil
      Path.type(rel) == :absolute -> nil
      rel == ".." or String.starts_with?(rel, "../") -> nil
      true -> rel
    end
  end

  defp relative_node_path(_workspace_path, _vct_root), do: nil

  defp commit_node(vct_root, rel, point) do
    before_sha = head_sha(vct_root)
    message = "vct: update context for #{point}"

    case Git.commit_paths(vct_root, rel, message) do
      {:ok, _output} ->
        # An empty commit is a normal no-op ("nothing to commit" is `{:ok, _}`
        # from `Git.commit/2`), so HEAD is the only honest signal of a change.
        case head_sha(vct_root) do
          sha when is_binary(sha) and sha != before_sha -> short_sha(sha)
          _unchanged_or_missing -> nil
        end

      {:error, reason} ->
        Logger.warning(
          "Runtime.Workspace: VCT context commit failed for #{point} (#{rel}): #{inspect(reason)}"
        )

        nil
    end
  end

  defp head_sha(vct_root) do
    case Git.rev_parse(vct_root) do
      {:ok, sha} when is_binary(sha) -> sha
      _other -> nil
    end
  end

  defp short_sha(sha) do
    binary_part(sha, 0, min(@vct_short_sha_length, byte_size(sha)))
  end
end
