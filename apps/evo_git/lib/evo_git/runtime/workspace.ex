defmodule EvoGit.Runtime.Workspace do
  @moduledoc """
  Workspace runtime — executes a task on a VCT WORKSPACE point as a WRITABLE
  multi-repository run (`docs/workspace-model.md` §3).

  A workspace is the PROJECT UNIT: an ordered list of real git repositories
  (`EvoGit.Core.Workspace`). The root agent works one directory ABOVE all of
  them, in a synthetic per-agent VIEW directory
  (`EvoGit.Runtime.Workspace.View`) whose entries are directory symlinks named
  by member `id`, each pointing at THAT agent's own worktree inside that
  member's repository (`EvoGit.AgentScheduler.WorkspaceWorktrees`). Every
  member is an ordinary git repository and all members share ONE branch name.

  ## Shape

  Follows `EvoGit.Runtime.Evolution` (a phase whose root agent is
  `EvoGit.Agents.Manager`) with two differences: the phylogenetic node is `nil`
  (a workspace owns no single repository HEAD) and the agent's context node is
  loaded against the workspace's physical directory, so the workspace's own
  `CONTEXT.md` renders first.

  Custom agent selection rides `EvoGit.Runtime.Helpers.build_root_agent_spec/7`
  unchanged, and the spec opts carry the workspace facts the scheduler and the
  prompt assembly read: `:workspace` (the canonical STRING-keyed map), the
  canonical `:workspace_point` and the `:vct_point`.

  ## The report

  `complete/3` delegates to `EvoGit.Runtime.Helpers.workspace_report/4`, which
  produces `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` for
  EVERY member plus the top-level `commit_sha`/`branch_name`, mirrored from the
  PRIMARY member, and `vct: %{point, commit_sha}` — the latter a best-effort
  VCT-root context commit (`EvoGit.Runtime.Workspace.ContextCommit`).
  """

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Helpers

  require Logger

  @doc """
  Runs a workspace task. Two entry arities:

    * `run(opts)` — objective read from `opts[:objective]` (default "")
    * `run(objective, opts)` — objective positional
  """
  def run(opts) when is_list(opts) do
    run(Keyword.get(opts, :objective, ""), opts)
  end

  @doc """
  Runs a workspace task with an explicit objective.

  `opts[:repo_path]` is the workspace's physical (materialized) directory — set
  by `EvoGit.TaskRegistry.RuntimeOpts` — and `opts[:workspace]` carries the
  workspace facts (a `%EvoGit.Core.Workspace{}` or its STRING-keyed map).

  Before dispatch the per-member `base_sha` map is captured from each member
  repository's HEAD; after a successful run `complete/3` composes the report.
  `{:error, _}` and `{:paused, _}` are propagated unchanged.
  """
  def run(objective, opts) when is_binary(objective) and is_list(opts) do
    # Fetch up front: a workspace run without its physical directory is a spec
    # error, and failing here names it instead of deep in a dispatch.
    repo_path = Keyword.fetch!(opts, :repo_path)

    case Workspace.from_opts(Keyword.get(opts, :workspace)) do
      nil ->
        Logger.error("Workspace: no workspace facts on the task opts (repo: #{repo_path})")

        {:error, :workspace_missing}

      %Workspace{} = workspace ->
        Logger.info(
          "Workspace: Starting for objective: #{objective} " <>
            "(#{Workspace.describe(workspace)}, repo: #{repo_path})"
        )

        dispatch(objective, opts, workspace)
    end
  end

  @doc """
  Builds the workspace root `%EvoGit.AgentSpec{}` WITHOUT dispatching.

  Exposed as a test seam. The spec has a `nil` phylogenetic node, the
  evolve-simple `EvoGit.Agents.Manager` root agent (or the agents.toml custom
  agent selected by `opts[:agent]`), a context node whose `repo` is the
  workspace's physical directory, and the workspace facts in `opts`
  (`:workspace`, `:workspace_point`, `:vct_point`). The runtime-only locator
  keys (`:repo_path`, `:node_path`, the raw workspace opt) are consumed here.
  """
  def build_spec(objective, opts \\ []) when is_binary(objective) and is_list(opts) do
    repo_path = Keyword.fetch!(opts, :repo_path)
    node_path = Keyword.get(opts, :node_path, "./")
    workspace = Workspace.from_opts(Keyword.get(opts, :workspace))
    point = workspace_point(workspace, opts)

    context_node = ContextNode.load(node_path, repo_path)

    spec_opts =
      opts
      |> Keyword.drop([
        :objective,
        :node_path,
        :repo_path,
        :workspace,
        "workspace",
        :workspace_point,
        "workspace_point",
        :vct_point,
        "vct_point",
        :foreign_repos,
        :linked_roots,
        :linked_missing
      ])
      |> put_workspace_facts(workspace, point)

    Helpers.build_root_agent_spec(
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
  Completes a successful workspace run: composes the report map through
  `EvoGit.Runtime.Helpers.workspace_report/4`.

  `bases` is the per-member `%{member_id => base_sha}` map captured before
  dispatch. `opts` must carry the workspace facts (`:workspace`) and may carry
  `:task_id` (the deterministic branch-name fallback) and `:vct_root` (a test
  seam for the VCT context commit).
  """
  @spec complete(Result.t(), map(), keyword()) :: {:ok, map()}
  def complete(%Result{} = result, bases, opts \\ []) when is_map(bases) and is_list(opts) do
    workspace = Workspace.from_opts(Keyword.get(opts, :workspace))

    Helpers.workspace_report(result, workspace, bases, opts)
  end

  @doc false
  # Test seam: when `:workspace_run_fun` (2-arity) is installed in the app env,
  # `run/2` delegates to it instead of the scheduler, so a task-selection test
  # can prove `TaskExecutor` routes a workspace point here without an LLM.
  # Absent in production.
  @spec run_fun() :: fun() | nil
  def run_fun, do: Application.get_env(:evo_git, :workspace_run_fun)

  # -- Dispatch --------------------------------------------------------------

  defp dispatch(objective, opts, workspace) do
    case run_fun() do
      fun when is_function(fun, 2) ->
        fun.(objective, opts)

      _ ->
        bases = member_bases(workspace)
        spec = build_spec(objective, opts)

        case AgentScheduler.run_agent(spec) do
          {:ok, %Result{} = result} ->
            complete(result, bases, opts)

          {:paused, _info} = paused ->
            paused

          error ->
            Logger.error("Workspace failed: #{inspect(error)}")
            error
        end
    end
  end

  # The per-member BASE of this run: each member repository's current HEAD, or
  # nil when it cannot be read. Captured BEFORE dispatch so `workspace_report/4`
  # can tell a changed member from an untouched one.
  defp member_bases(%Workspace{members: members}) do
    Enum.reduce(members, %{}, fn member, acc ->
      Map.put(acc, member.id, member_head(member))
    end)
  end

  defp member_head(%Workspace.Member{path: path}) when is_binary(path) and path != "" do
    case Git.rev_parse(path) do
      {:ok, sha} when is_binary(sha) and sha != "" -> sha
      _unavailable -> nil
    end
  end

  defp member_head(_member), do: nil

  # -- Spec facts ------------------------------------------------------------

  defp put_workspace_facts(spec_opts, nil, _point), do: spec_opts

  defp put_workspace_facts(spec_opts, %Workspace{} = workspace, point) do
    spec_opts
    |> Keyword.put(:workspace, Workspace.to_map(workspace))
    |> maybe_put_point(:workspace_point, point)
    |> maybe_put_point(:vct_point, point)
  end

  defp maybe_put_point(spec_opts, key, point)
       when is_binary(point) and point != "",
       do: Keyword.put(spec_opts, key, point)

  defp maybe_put_point(spec_opts, _key, _point), do: spec_opts

  # The canonical point of the workspace; the explicit opts are a fallback for a
  # spec built without workspace facts.
  defp workspace_point(%Workspace{point: point}, opts) do
    if is_binary(point) and point != "", do: point, else: point_from_opts(opts)
  end

  defp workspace_point(nil, opts), do: point_from_opts(opts)

  defp point_from_opts(opts) do
    case Keyword.get(opts, :workspace_point) || Keyword.get(opts, :vct_point) do
      point when is_binary(point) and point != "" -> point
      _absent -> nil
    end
  end
end
