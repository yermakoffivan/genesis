defmodule EvoGit.AgentScheduler.WorkspaceDispatch do
  @moduledoc """
  The WORKSPACE-run half of `EvoGit.AgentScheduler.Dispatch`.
  A workspace run is one root agent above the member repositories of a VCT
  workspace point (`docs/workspace-model.md` §3): it owns ONE ordinary git
  worktree per member repository plus its OWN worktree of the VCT root
  repository (`EvoGit.AgentScheduler.WorkspaceWorktree`). The agent's cwd is
  that worktree's `workspaces/<slug>` directory — one directory symlink per
  reached member plus the workspace's own `CONTEXT.md` — so nothing runs in a
  member repository and no non-git view directory exists anymore. This module
  owns every fact and git operation that shape needs, so `Dispatch` only has to
  ask it three questions:
    * `spec/1` — the `%EvoGit.Core.Workspace{}` facts of a workspace spec, or
      `nil` for every other spec (the ONE predicate the callers branch on);
    * `put_facts/4` — the `%SchedMeta{}` facts (member worktrees + workspace
      directory) and the worktree value a workspace dispatch records (nothing
      for a repo-less spec, which provisions no worktrees);
    * `commit_pending_members/0` — the auto-commit fallback over the member
      worktrees the CALLING agent process tracks.
  Every function here is total and returns an ordinary value for a
  non-workspace agent, so an ordinary dispatch's behaviour stays
  byte-identical.
  """
  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.Core.Workspace

  @doc """
  The `%EvoGit.Core.Workspace{}` facts of a WORKSPACE spec, or `nil` for every
  other spec.

  Both channels are honoured — the struct field `AgentSpec.new/5` promotes from
  the `:workspace` opt, and a hand-built spec's own opt — and the value is
  normalized through `Workspace.from_opts/1`, which is TOTAL.
  """
  @spec spec(map()) :: Workspace.t() | nil
  def spec(%{__struct__: EvoGit.AgentSpec} = spec) do
    Workspace.from_opts(spec.workspace) || Workspace.from_opts(Keyword.get(spec.opts, :workspace))
  end

  def spec(_spec), do: nil

  @doc """
  Records a workspace run's durable facts on the `%SchedMeta{}` row: the
  task-scoped path inside EVERY member repository (in member order) and the
  agent's PLANNED workspace directory inside its own VCT-root worktree, with
  `worktree` naming the PRIMARY member's worktree (the value every single-repo
  consumer reads).

  The planned workspace directory is computed with NO I/O —
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>` — because the
  worktree itself is created by the session's workspace arm, not here.

  Answers `{meta, worktree}`; a non-workspace spec AND a repo-less spec get
  their meta and worktree back unchanged (a repo-less session provisions
  nothing).
  """
  @spec put_facts(map(), map(), pos_integer(), String.t() | nil) ::
          {map(), String.t() | nil}
  def put_facts(meta, spec, task_local_id, worktree_path) do
    # A repo-less spec provisions nothing, so it records NO member worktree map /
    # workspace dir, while `spec/1` still classifies it as a workspace so
    # `Dispatch.resolve_agent_repo_root/2` resolves the workspace's PHYSICAL dir.
    if repo_less?(spec) do
      {meta, worktree_path}
    else
      case spec(spec) do
        %Workspace{} = workspace ->
          member_worktrees =
            EvoGit.AgentScheduler.WorkspaceWorktrees.paths(
              workspace,
              meta,
              task_local_id
            )

          workspace_view = planned_workspace_dir(meta, task_local_id, workspace.slug)
          primary_worktree = primary_member_worktree(workspace, member_worktrees)

          meta = %{
            meta
            | member_worktrees: member_worktrees,
              workspace_view: workspace_view,
              worktree: primary_worktree || worktree_path
          }

          {meta, primary_worktree || worktree_path}

        _ordinary_spec ->
          {meta, worktree_path}
      end
    end
  end

  # The spec's repo-less marker (the `:repo_less` opt every dispatch path reads),
  # TOTAL for any spec shape.
  defp repo_less?(%{opts: opts}) when is_list(opts), do: Keyword.get(opts, :repo_less) == true
  defp repo_less?(_spec), do: false

  @doc """
  The ONE planned cwd of a workspace run:
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>`.

  The run's cwd is that directory inside its OWN worktree of the VCT root
  repository — one member symlink per reached member plus the workspace's own
  `CONTEXT.md` — never anything under a member repository. It is a PURE
  computation: the worktree is created later by the session's workspace arm.

  A meta whose spec carries no workspace facts (defensive only — the dispatch
  classifies a workspace spec before it records anything) falls back TOTALly to
  the bare worktree path, so the caller never gets a half-built
  `workspaces/` child of a path that is not a workspace run.
  """
  @spec view_path(map(), pos_integer()) :: String.t()
  def view_path(meta, task_local_id),
    do: planned_workspace_dir(meta, task_local_id, meta_workspace_slug(meta))

  # The planned workspace directory of one agent: its VCT-root worktree joined
  # with `workspaces/<slug>`, or the bare worktree when there is no slug.
  defp planned_workspace_dir(meta, task_local_id, slug) do
    worktree = WorkspaceWorktree.path(meta, task_local_id)

    case slug do
      slug when is_binary(slug) and slug != "" -> WorkspaceWorktree.workspace_dir(worktree, slug)
      _absent -> worktree
    end
  end

  defp meta_workspace_slug(meta) when is_map(meta) do
    case spec(Map.get(meta, :spec)) do
      %Workspace{slug: slug} -> slug
      _none -> nil
    end
  end

  defp meta_workspace_slug(_meta), do: nil

  @doc """
  A workspace run's physical directory: the workspace's own materialized
  directory when it resolved one, else the spec's context-node repo.
  """
  @spec repo_root(Workspace.t(), map()) :: String.t() | nil
  def repo_root(%Workspace{path: path}, _spec) when is_binary(path) and path != "", do: path

  def repo_root(_workspace, %{context_node: %{repo: repo}}) when is_binary(repo) and repo != "",
    do: repo

  def repo_root(_workspace, _spec), do: nil

  @doc """
  Commits every member worktree the CALLING agent process tracks (its
  `Process.get(:member_worktrees)` map), BEST EFFORT per member, and records
  `member_id => sha` plus the primary member's worktree on the process
  dictionary — what the workspace runtime rolls up into its report.

  NO git is ever run without a member worktree to run it IN:

    * a process that is not a workspace run at all answers `:not_workspace`, so
      the caller keeps its ordinary single-worktree behaviour;
    * a WORKSPACE process (`:workspace` / `:workspace_view` installed) that
      tracks NO member worktree is a HARD NO-OP answering `:ok` — its cwd is
      the `workspaces/<slug>` directory of its own VCT-root worktree, so an
      `add --all` there would commit the VCT tree (member entries are symlinks,
      ignored by the VCT root `.gitignore`) instead of any member's work.
  """
  @spec commit_pending_members() :: :ok | :not_workspace
  def commit_pending_members do
    case workspace_member_worktrees() do
      worktrees when map_size(worktrees) > 0 ->
        commit_members(worktrees)

      _absent_or_empty ->
        workspace_process_noop()
    end
  end

  # A workspace process without a single tracked member worktree: a no-op, never
  # a fallback to the process's own (non-repository) cwd.
  defp workspace_process_noop do
    if workspace_process?() do
      Logger.warning(
        "Agent: workspace run tracks no member worktree — nothing to commit " <>
          "(no git is run outside a member repository)"
      )

      :ok
    else
      :not_workspace
    end
  end

  # `true` when this process carries the workspace facts `Session.Setup` installs
  # for a workspace run. An ordinary process installs none of them.
  defp workspace_process? do
    case Process.get(:workspace) do
      %{} = workspace -> map_size(workspace) > 0
      _absent -> is_binary(Process.get(:workspace_view))
    end
  end

  # Commits every member worktree (BEST EFFORT per member: a failure is logged
  # and the remaining members still commit).
  defp commit_members(worktrees) do
    commits =
      Enum.reduce(worktrees, %{}, fn {member_id, worktree_path}, acc ->
        case commit_member(worktree_path) do
          {:ok, sha} when is_binary(sha) and sha != "" ->
            Map.put(acc, to_string(member_id), sha)

          _skipped_or_failed ->
            acc
        end
      end)

    Process.put(:workspace_member_commits, commits)
    Process.put(:workspace_primary_worktree, primary_member_worktree_path(worktrees))
    :ok
  end

  # The PRIMARY member's worktree path (the member whose role is `"primary"`,
  # else the first), falling back to the lexicographically first tracked member
  # worktree so the value is never `nil` while any member worktree exists.
  defp primary_member_worktree(workspace, member_worktrees) do
    primary_id =
      case Workspace.primary(workspace) do
        %{id: id} -> id
        _none -> nil
      end

    Map.get(member_worktrees, primary_id) ||
      member_worktrees |> Map.values() |> Enum.sort() |> List.first()
  end

  # The primary member's worktree as the process dictionary knows the roster
  # (`Process.get(:workspace)`), falling back to the first sorted worktree.
  defp primary_member_worktree_path(worktrees) do
    (primary_member_id() && Map.get(worktrees, primary_member_id())) ||
      worktrees |> Map.values() |> Enum.sort() |> List.first()
  end

  defp primary_member_id do
    case Process.get(:workspace) do
      %{"members" => members} when is_list(members) ->
        members = Enum.filter(members, &is_map/1)
        primary = Enum.find(members, &(Map.get(&1, "role") == "primary")) || List.first(members)

        case primary do
          %{"id" => id} when is_binary(id) -> id
          _none -> nil
        end

      _absent ->
        nil
    end
  end

  defp commit_member(worktree_path) when is_binary(worktree_path) and worktree_path != "" do
    case do_commit_member(worktree_path) do
      {:ok, sha} ->
        {:ok, sha}

      {:error, reason} ->
        Logger.warning(
          "Agent: workspace auto-commit for member worktree #{worktree_path} failed " <>
            "(best-effort, ignoring): #{inspect(reason)}"
        )

        :error
    end
  end

  defp commit_member(_worktree_path), do: :error

  # ONE member's commit: a clean worktree answers its HEAD sha without a
  # commit, otherwise the changes are staged and committed first.
  defp do_commit_member(worktree_path) do
    with {:ok, changes} <- Git.status(worktree_path) do
      if changes == "" do
        Git.rev_parse(worktree_path)
      else
        with {:ok, _} <- Git.run(["add", "--all"], worktree_path),
             {:ok, _} <- Git.commit(worktree_path, "Agent: auto-commit fallback") do
          Logger.info(
            "Agent: Auto-committing pending changes in member worktree #{worktree_path}"
          )

          Git.rev_parse(worktree_path)
        end
      end
    end
  end

  # The member worktrees of THIS process's workspace run, or `%{}` for every
  # other agent.
  defp workspace_member_worktrees do
    case Process.get(:member_worktrees) do
      %{} = worktrees when map_size(worktrees) > 0 -> worktrees
      _absent_or_empty -> %{}
    end
  end
end
