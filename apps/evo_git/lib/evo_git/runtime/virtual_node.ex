defmodule EvoGit.Runtime.VirtualNode do
  @moduledoc """
  Virtual-node runtime — executes a task on a VCT WORKSPACE point.

  A workspace point owns no git repository: its physical directory
  (`<data_dir>/vct/workspaces/<name>`) holds one symlink per linked project,
  and the root repository tracks contexts only (`docs/vct-links.md` §4, §6).
  The run therefore has a REAL working directory but **no worktree, no branch,
  no merge, no PR and no repo-level git initialization**: the agent reads
  across the linked projects and may evolve the node's own `CONTEXT.md` through
  the context tools.

  ## Shape

  Follows `EvoGit.Runtime.SelfReflective` (a `phylo_node`-less root agent) with
  one difference: `context_node.repo` is the workspace's physical directory, so
  the ordinary context chain renders from that working directory.

  The root agent is the evolve-simple `EvoGit.Agents.Manager`. Model selection
  rides the same `EvoGit.Runtime.Helpers.normalize_model_selection_opts/1`
  path. The spec opts carry the virtual-node facts the prompt assembly reads
  (`:virtual_node`, `:vct_point`, `:linked_roots`, `:linked_missing`), derived
  once here: the linked roots come from
  `EvoGit.Core.LinkedRoot.for_task/2` over the task's foreign repos plus the
  workspace's resolved members, and the VCT is total, so an unavailable VCT
  simply yields empty lists (never an error).

  ## The VCT commit

  A virtual-node task produces no code diff, so its auditable artefact is a
  commit in the VCT root repository. After a successful run this module
  stages ONLY the node's own `<node>/CONTEXT.md` and commits it there —
  through `EvoGit.Adapters.Git` from Elixir, never through the agent's sandbox
  (the agent cannot write `.git`). The member symlinks below the node stay
  untracked because their targets are machine-local, and a node without a
  `CONTEXT.md` performs no git operation at all. An empty commit (the agent
  only read) records a `nil` commit SHA, and ANY git failure is logged
  without failing the task.
  """

  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler
  alias EvoGit.Adapters.Git
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.LinkedRoot

  require Logger

  @vct_short_sha_length 12
  @context_file_name "CONTEXT.md"

  @doc """
  Runs a virtual-node task. Two entry arities:

    * `run(opts)` — objective read from `opts[:objective]` (default "")
    * `run(objective, opts)` — objective positional

  `opts[:repo_path]` is the workspace's physical directory (set by
  `EvoGit.TaskRegistry.RuntimeOpts`); `opts[:vct_point]` names the workspace.

  On success returns the virtual-node result map wrapped in `{:ok, _}`:
  `result`, a nil top-level `commit_sha`/`branch_name`/`tag`, `repos: %{}` (no
  branch/merge/review may treat the node as a repository) and
  `vct: %{point: point, commit_sha: short_sha | nil}`. `{:error, reason}` is
  propagated unchanged (TaskRegistry maps it to `:failed`).
  """
  def run(opts) when is_list(opts) do
    run(Keyword.get(opts, :objective, ""), opts)
  end

  def run(objective, opts) when is_binary(objective) and is_list(opts) do
    # Fetch up front: a virtual-node task without its physical directory is a
    # spec error, and failing here names it instead of deep in a dispatch.
    repo_path = Keyword.fetch!(opts, :repo_path)
    node_path = Keyword.get(opts, :node_path, "./")
    point = Keyword.get(opts, :vct_point)

    Logger.info(
      "VirtualNode: Starting for objective: #{objective} " <>
        "(node: #{point || node_path}, repo: #{repo_path})"
    )

    case test_run_fun() do
      fun when is_function(fun, 2) ->
        fun.(objective, opts)

      _ ->
        spec = build_spec(objective, opts)

        case AgentScheduler.run_agent(spec) do
          {:ok, %Result{} = result} ->
            complete(result, point, repo_path)

          error ->
            Logger.error("VirtualNode failed: #{inspect(error)}")
            error
        end
    end
  end

  @doc """
  Builds the virtual-node root `%EvoGit.AgentSpec{}` WITHOUT dispatching.

  Exposed as a test seam. The spec has a `nil` phylogenetic node, the
  evolve-simple `EvoGit.Agents.Manager` root agent, a context node whose
  `repo` is the workspace's physical directory, and the virtual-node facts in
  `opts` (`:virtual_node: true`, `:vct_point`, `:linked_roots`,
  `:linked_missing`).
  """
  def build_spec(objective, opts \\ []) when is_binary(objective) and is_list(opts) do
    repo_path = Keyword.fetch!(opts, :repo_path)
    node_path = Keyword.get(opts, :node_path, "./")
    point = Keyword.get(opts, :vct_point)

    context_node = ContextNode.load(node_path, repo_path)

    {roots, missing} =
      LinkedRoot.for_task(
        Keyword.get(opts, :foreign_repos, []),
        workspace_members(point)
      )

    spec_opts =
      opts
      |> Keyword.drop([
        :objective,
        :node_path,
        :repo_path,
        :vct_point,
        :foreign_repos,
        :linked_roots,
        :linked_missing
      ])
      |> Keyword.put(:virtual_node, true)
      |> Keyword.put(:vct_point, point)
      |> Keyword.put(:linked_roots, roots)
      |> Keyword.put(:linked_missing, missing)

    EvoGit.Runtime.Helpers.build_root_agent_spec(
      context_node,
      nil,
      EvoGit.Agents.Manager,
      objective,
      spec_opts,
      [],
      nil
    )
  end

  @doc """
  Completes a successful virtual-node run: best-effort VCT-root context commit,
  then the result map. `opts` may carry `:vct_root` to override the resolved
  root (a test seam); production always uses `EvoGit.VCT.root_dir/0`.
  """
  @spec complete(Result.t(), String.t() | nil, String.t(), keyword()) :: {:ok, map()}
  def complete(%Result{} = result, point, repo_path, opts \\ []) do
    vct_sha = commit_context(point, repo_path, opts)
    {:ok, result_map(result, point, vct_sha)}
  end

  @doc """
  Commits the node's own `CONTEXT.md` in the VCT root repository, best effort.

  ONLY the node's context file is staged — never its directory, whose member
  symlinks are machine-local and git-ignored. Returns the abbreviated commit
  SHA, or `nil` when there is nothing to commit (the agent only read or the
  node has no `CONTEXT.md`), when the physical directory is not under the VCT
  root, when `point` is not a workspace point, or when any git step fails — a
  VCT commit NEVER fails the task.
  """
  @spec commit_context(String.t() | nil, String.t() | nil, keyword()) :: String.t() | nil
  def commit_context(point, repo_path, opts \\ []) do
    vct_root = Keyword.get(opts, :vct_root) || EvoGit.VCT.root_dir()

    with true <- EvoGit.VCT.workspace_point?(point),
         true <- is_binary(vct_root),
         rel when is_binary(rel) <- relative_node_path(repo_path, vct_root),
         file_rel = rel <> "/" <> @context_file_name,
         true <- File.regular?(Path.join(vct_root, file_rel)) do
      commit_node(vct_root, file_rel, point)
    else
      _ -> nil
    end
  end

  # -- spec / result ---------------------------------------------------------

  defp workspace_members(point) when is_binary(point),
    do: EvoGit.VCT.workspace_members(point)

  defp workspace_members(_point), do: []

  # Mirrors `EvoGit.Runtime.Helpers.report_map/5`'s atom-key convention (the
  # persisted copy reaches readers string-keyed through `EvoGit.Store.Codec`).
  # `repos` is EMPTY on purpose: the node owns no branch and no merge, so no
  # review surface may treat it as a repository.
  defp result_map(%Result{} = result, point, vct_sha) do
    %{
      result: result.result,
      commit_sha: nil,
      branch_name: nil,
      tag: nil,
      repos: %{},
      vct: %{point: point, commit_sha: vct_sha}
    }
    |> maybe_put_usage(result.usage)
    |> maybe_put_agent_count(result.agent_count)
  end

  defp maybe_put_usage(map, nil), do: map
  defp maybe_put_usage(map, usage), do: Map.put(map, :usage, usage)

  defp maybe_put_agent_count(map, count) when is_integer(count),
    do: Map.put(map, :agent_count, count)

  defp maybe_put_agent_count(map, _count), do: map

  # -- VCT commit ------------------------------------------------------------

  # The node's physical directory must live UNDER the VCT root; a path outside
  # it (or the root itself, "." ) is not a node this tree tracks.
  defp relative_node_path(repo_path, vct_root)
       when is_binary(repo_path) and is_binary(vct_root) do
    rel =
      repo_path
      |> Path.relative_to(vct_root)
      |> EvoGit.Platform.normalize_separators()

    cond do
      rel in [".", ""] -> nil
      Path.type(rel) == :absolute -> nil
      rel == ".." or String.starts_with?(rel, "../") -> nil
      true -> rel
    end
  end

  defp relative_node_path(_repo_path, _vct_root), do: nil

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
          "VirtualNode: VCT context commit failed for #{point} (#{rel}): #{inspect(reason)}"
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

  # -- test seam -------------------------------------------------------------

  # `@doc false` seam: when `:virtual_node_run_fun` (2-arity) is installed in
  # the app env, `run/2` delegates to it instead of the scheduler, so a task
  # selection test can prove `TaskExecutor` routes here without an LLM.
  # Absent in production.
  defp test_run_fun, do: Application.get_env(:evo_git, :virtual_node_run_fun)
end
