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

  Custom agent selection rides `EvoGit.Runtime.Helpers.build_root_agent_spec/6`
  unchanged: a plain evolve run defaults to `EvoGit.Agents.Manager`, while a
  `mode: "custom"` workspace run runs the agents.toml agent at the WORKSPACE
  level (`EvoGit.Agents.Custom`, resolved by `Helpers.resolve_root_agent/2`) —
  exactly like `EvoGit.Runtime.Evolution`'s custom path, including the
  `ArgumentError` raised BEFORE any repo I/O when the mode is custom and no
  `:agent` id was supplied. The spec opts carry the workspace facts the
  scheduler and the prompt assembly read: `:workspace` (the canonical
  STRING-keyed map), the canonical `:workspace_point` and the `:vct_point`.

  ## The report and its bases

  `complete/3` delegates to `EvoGit.Runtime.Helpers.workspace_report/4`, which
  produces `repos: %{member_id => %{commit_sha, branch_name, base_sha}}` for
  EVERY member plus the top-level `commit_sha`/`branch_name`, mirrored from the
  PRIMARY member, and `vct: %{point, commit_sha}` — the latter a best-effort
  VCT-root context commit (`EvoGit.Runtime.Workspace.ContextCommit`).

  The per-member `base_sha` map comes from `member_bases/2`: each member's
  seeded starting commit from a previous workspace task (`opts[:workspace_bases]`,
  a continued/merge task) when that commit RESOLVES in that member repository,
  else that member repository's current HEAD. `:workspace_bases` is a
  runtime-only locator key: it is never persisted on the task row, and its
  per-member seed rides the agent spec opts so
  `EvoGit.AgentScheduler.WorkspaceWorktrees.ensure_all/5` bases every member
  worktree on exactly the commit the report names as `base_sha`.
  """

  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Helpers
  alias EvoGit.Runtime.Workspace.View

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

  Before dispatch the per-member `base_sha` map is captured by `member_bases/2`:
  each member's starting commit seeded from `opts[:workspace_bases]` when a
  continued/merge task put one there AND it resolves in that member repository,
  else that member repository's HEAD. The same seed map rides the spec opts, so
  every member worktree is created from the commit the report names. After a
  successful run `complete/3` composes the report, then the run's private view
  directories are reclaimed; a failed run reclaims them too. `{:error, _}` and
  `{:paused, _}` are propagated unchanged.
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
  evolve-simple `EvoGit.Agents.Manager` root agent (a `mode: "custom"` run gets
  `EvoGit.Agents.Custom` plus the resolved agent opts instead), a context node
  whose `repo` is the workspace's physical directory, and the workspace facts in
  `opts` (`:workspace`, `:workspace_point`, `:vct_point`) together with the
  runtime-only per-member seed (`:workspace_bases`) the worktree creation reads.
  The runtime-only locator keys (`:repo_path`, `:node_path`, the raw workspace
  opt) are consumed here and never reach the spec.
  """
  def build_spec(objective, opts \\ []) when is_binary(objective) and is_list(opts) do
    # A custom-mode workspace run without its agent id is a SPEC error: raise
    # BEFORE any repo/context I/O, exactly like `Runtime.Evolution.run/2`.
    ensure_custom_agent!(opts)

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
        :workspace_bases,
        "workspace_bases",
        :linked_roots,
        :linked_missing
      ])
      |> put_workspace_facts(workspace, point)

    spec =
      Helpers.build_root_agent_spec(
        context_node,
        nil,
        default_root_module(opts),
        objective,
        spec_opts,
        nil
      )

    # `Helpers.build_root_agent_spec/6` rebuilds the spec opts from its own
    # fixed key list, so the runtime-only per-member seed is re-attached HERE —
    # the ONE spec opt a workspace run adds beyond that list.
    put_spec_seed(spec, opts)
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
        bases = member_bases(workspace, Keyword.get(opts, :workspace_bases))
        spec = build_spec(objective, opts)

        case AgentScheduler.run_agent(spec) do
          {:ok, %Result{} = result} ->
            # The report (and the per-member commits it names) exists now, so
            # the run's private VIEW directories are no longer needed.
            report = complete(result, bases, opts)
            reclaim_view(opts)
            report

          {:paused, _info} = paused ->
            paused

          error ->
            Logger.error("Workspace failed: #{inspect(error)}")
            reclaim_view(opts)
            error
        end
    end
  end

  # Best-effort reclaim of this run's view directories (the task-level
  # `<data_dir>/workspace_views/<task_id>` tree, which covers the root agent,
  # its subagents and any crash-retry leftover) — `EvoGit.Runtime.Workspace.View`
  # never raises and never touches a member worktree. Called at the END of a
  # run, AFTER the report and the per-member commits exist.
  defp reclaim_view(opts) do
    View.remove_task(Keyword.get(opts, :task_id))
    :ok
  end

  @doc """
  The per-member BASE map of this run: `%{member_id => commit_sha | nil}`.

  `seeded` is the runtime-only `:workspace_bases` map a continued/merge task
  carries — the starting commit a previous workspace task reported for that
  member. A seeded value is used ONLY when that commit resolves inside THAT
  member repository, and the answer is the commit the member worktree is
  actually created from: the resolution is the ONE shared
  `EvoGit.AgentScheduler.WorkspaceWorktrees.member_base/3`. A seeded sha that
  does not resolve there (a stale commit, or a sha from a different repository)
  is IGNORED with one warning and the member falls back to its repository's
  current HEAD (`nil` when the path is nil/blank or the HEAD cannot be read).

  Captured BEFORE dispatch so `workspace_report/4` can tell a changed member
  from an untouched one, and guaranteed to agree with what the worktree
  creation did.
  """
  @spec member_bases(Workspace.t(), map() | nil) ::
          %{optional(String.t()) => String.t() | nil}
  def member_bases(%Workspace{members: members}, seeded \\ nil) do
    Enum.reduce(members, %{}, fn member, acc ->
      Map.put(acc, member.id, member_base(member, seeded))
    end)
  end

  defp member_base(%Workspace.Member{id: id, path: path}, seeded) do
    case WorkspaceWorktrees.member_base(id, path, seeded) do
      {:ok, sha} -> sha
      {:error, _reason} -> nil
    end
  end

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

  # The runtime-only per-member seed map rides the spec opts so the member
  # worktrees are based on exactly the commits `member_bases/2` reports.
  # Canonicalized to the ATOM key (the string spelling a decoded row carries is
  # read and replaced); absent/nil/empty leaves the spec untouched.
  defp put_spec_seed(spec, opts) do
    case workspace_bases_opt(opts) do
      bases when is_map(bases) and map_size(bases) > 0 ->
        %{spec | opts: Keyword.put(spec.opts || [], :workspace_bases, bases)}

      _absent ->
        spec
    end
  end

  defp workspace_bases_opt(opts) do
    case Keyword.get(opts, :workspace_bases) do
      nil ->
        case List.keyfind(opts, "workspace_bases", 0) do
          {"workspace_bases", bases} -> bases
          _absent -> nil
        end

      bases ->
        bases
    end
  end

  # A `mode: "custom"` workspace run runs the agents.toml agent at the
  # WORKSPACE level. The STRING spelling is what `RuntimeOpts` admits (it raises
  # on atom modes); the atom spelling is accepted for a direct caller. Missing
  # `:agent` under custom mode is a SPEC error — raise BEFORE any repo/context
  # I/O, mirroring `EvoGit.Runtime.Evolution.run/2`.
  defp ensure_custom_agent!(opts) do
    if custom_mode?(Keyword.get(opts, :mode)) and Keyword.get(opts, :agent) in [nil, ""] do
      raise ArgumentError,
            "custom mode requires an agent id; pass agent: <id> (defined in agents.toml)"
    end

    :ok
  end

  defp default_root_module(opts) do
    if custom_mode?(Keyword.get(opts, :mode)),
      do: EvoGit.Agents.Custom,
      else: EvoGit.Agents.Manager
  end

  defp custom_mode?(:custom), do: true
  defp custom_mode?("custom"), do: true
  defp custom_mode?(_mode), do: false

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
