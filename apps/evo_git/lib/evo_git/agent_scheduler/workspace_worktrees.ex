defmodule EvoGit.AgentScheduler.WorkspaceWorktrees do
  @moduledoc """
  Worktree planning and creation for a WORKSPACE run: ONE ordinary git worktree
  per required member, inside that member's own repository, on ONE branch name
  shared across the members (`docs/workspace-model.md` §3).

  A workspace run's agent works ABOVE the member repositories: each member gets
  `<member_path>/.genesis/workers/<worker>` on the task's shared branch. A
  CONTINUED/merge task seeds a per-member starting commit
  (`spec.opts[:workspace_bases]`, the previous workspace task's `repos` map), and
  a member is based on it when that commit RESOLVES in THAT member repository,
  else on that member repository's current HEAD — so a member's real working
  tree is never written. The agents run in a VCT-root worktree whose
  `<worktree>/workspaces/<slug>` directory holds one directory symlink per
  member (`EvoGit.AgentScheduler.WorkspaceWorktree`).

  Creation REUSES the single-repo pipeline verbatim — each member is created
  through `EvoGit.AgentScheduler.Worktrees.prepare_new_worktree/5` with a
  member-scoped spec (`repo_id: member_id`, a phylo node pinned to that
  member's HEAD), so leftover cleanup, the CoW path, `git worktree add`, the
  linked-worktree guard and the branch naming are exactly the ordinary ones and
  the shared branch name applies in every repository.

  All functions are TOTAL: inputs are read defensively (a workspace may arrive
  as a `%EvoGit.Core.Workspace{}`, an atom-keyed map or the STRING-keyed
  `EvoGit.Core.Workspace.to_map/1` shape) and every failure is an error tuple.
  """

  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorktreeRetry
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.Core.PhyloGraphNode

  @doc """
  The worktree DIRECTORY name one agent uses in every member repository:
  `worker_T<task_number>_A<task_local_id>` — the ordinary task-scoped name, so
  cleanup that derives a repo root from the literal `/.genesis/workers/` split
  keeps working unchanged.
  """
  @spec worker_name(map() | term(), pos_integer() | term()) :: String.t()
  def worker_name(meta, task_local_id),
    do: "worker_T#{task_number(meta)}_A#{task_local_id}"

  @doc """
  The worktree path of every member, in workspace member order:
  `member_id => <member.path>/.genesis/workers/<worker_name>`.

  A member with no `path` (an unresolved member) is skipped — it cannot be
  executed in — and so is a member without an `id`. Returns `%{}` for a
  workspace with no usable member.
  """
  @spec paths(term(), map() | term(), pos_integer() | term()) :: %{String.t() => String.t()}
  def paths(workspace, meta, task_local_id) do
    name = worker_name(meta, task_local_id)

    workspace
    |> members()
    |> Enum.reduce(%{}, fn member, acc ->
      case {member_id(member), member_path(member)} do
        {id, path} when is_binary(id) and is_binary(path) and path != "" ->
          Map.put(acc, id, Path.join(Worktrees.workers_dir(path), name))

        _unusable_member ->
          acc
      end
    end)
  end

  @doc """
  Creates the worktree of EVERY member of `workspace` (in workspace order), each
  based on the per-member SEEDED commit when `spec.opts[:workspace_bases]`
  carries one that resolves in that member repository, else on that member
  repository's current HEAD, and on the task's one shared branch name.

  `member_worktrees` is the `member_id => worktree_path` map `paths/3`
  answered. `spec` is the agent's spec; it is REBASED per member
  (`repo_id: member_id`, a phylo node whose `repo`/`base_commit`/
  `current_commit` are that member's path and HEAD) so
  `Worktrees.prepare_new_worktree/5` does its ordinary work inside that
  repository.

  Returns `{:ok, %{member_id => worktree_path}}` for the members created here
  or `{:error, {:workspace_worktree_failed, member_id, reason}}` for the first
  failure — in which case the worktrees this call already created are DESTROYED
  again (directory, registration, branch), so a failed workspace setup leaves
  no residue behind. A missing agent-state row (no branch name can be derived)
  answers `{:error, {:agent_state_missing, agent_id}}`.

  The agent-state row's single `current_commit` ends up carrying the LAST
  member's base — a workspace run's per-member facts live in the result's
  `repos` map, never in that single-valued field.
  """
  @spec ensure_all(term(), map(), EvoGit.AgentSpec.t(), map(), pos_integer()) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def ensure_all(workspace, member_worktrees, spec, meta, agent_id) do
    case Store.get_agent_state(agent_id) do
      {:ok, %{task_local_id: task_local_id}} when is_integer(task_local_id) ->
        branch_name = Worktrees.branch_for(meta, task_local_id, spec)

        do_ensure_all(workspace, member_worktrees, spec, meta, agent_id, branch_name)

      _missing_or_incomplete_row ->
        {:error, {:agent_state_missing, agent_id}}
    end
  end

  @doc """
  Best-effort, TOTAL removal of a workspace run's member worktrees: one
  `EvoGit.AgentScheduler.Worktrees.destroy/3` per `member_id => worktree_path`
  pair.

  The repository root comes from the workspace member's own path, falling back
  to the worktree path's `.genesis/workers/` shape; the branch is read from the
  worktree itself (`git rev-parse --abbrev-ref HEAD`) so a resumed run's
  persisted branch is deleted too. A member whose worktree is already gone is a
  silent no-op. Always answers `:ok`.
  """
  @spec cleanup(map() | Enumerable.t() | term(), term()) :: :ok
  def cleanup(member_worktrees, workspace) do
    Enum.each(pairs(member_worktrees), fn {member_id, worktree_path} ->
      destroy_member(workspace, member_id, worktree_path)
    end)

    :ok
  end

  # --- Internals ---

  defp do_ensure_all(workspace, member_worktrees, spec, meta, agent_id, branch_name) do
    paths = Map.new(pairs(member_worktrees))
    workspace_members = members(workspace)
    seeded = seeded_bases(spec)

    workspace_members
    |> Enum.reduce_while({:ok, %{}, []}, fn member, {:ok, created, done} ->
      case create_member(member, paths, spec, meta, agent_id, seeded, done) do
        {:ok, id, path, done} ->
          {:cont, {:ok, Map.put(created, id, path), done}}

        {:skip, done} ->
          {:cont, {:ok, created, done}}

        {:error, reason, done} ->
          {:halt, {:error, reason, done}}
      end
    end)
    |> case do
      {:ok, created, _done} ->
        {:ok, created}

      {:error, reason, done} ->
        # Undo EXACTLY what this call created (the branch name is the same in
        # every repository, so it is always the one just created).
        destroy_created(done, branch_name)

        Logger.warning(
          "WorkspaceWorktrees: workspace #{inspect(workspace_name(workspace))} setup failed " <>
            "after #{length(done)} member worktree(s) were created; they were removed: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  # One member's worktree, through the ORDINARY single-repo pipeline. `done`
  # carries what this call already created, so a later failure can undo exactly
  # that.
  defp create_member(member, paths, spec, meta, agent_id, seeded, done) do
    case {member_id(member), member_path(member)} do
      {id, path} when is_binary(id) and is_binary(path) and path != "" ->
        case Map.get(paths, id) do
          worktree_path when is_binary(worktree_path) and worktree_path != "" ->
            create_member_worktree(id, path, worktree_path, spec, meta, agent_id, seeded, done)

          _no_planned_path ->
            {:skip, done}
        end

      _unusable_member ->
        {:skip, done}
    end
  end

  defp create_member_worktree(id, path, worktree_path, spec, meta, agent_id, seeded, done) do
    # The member's base is resolved FIRST: a member path that is not a git
    # repository must fail before anything is written under it (in particular
    # before `.genesis/workers` is created at a path that does not exist).
    with {:ok, base} <- member_base(id, path, seeded),
         :ok <- ensure_workers_dir(path) do
      # The MEMBER spec is what the whole create pipeline runs on: it is the
      # argument of `prepare_new_worktree/5`, which passes it on to the prepare
      # step, so the worktree is based at THIS member's resolved base (its seeded
      # commit when that resolves, else its HEAD) on the shared branch (the
      # agent's own spec, whose `phylo_node` is nil for a workspace root, is
      # never dereferenced).
      member_spec = member_spec(spec, id, path, base)

      case Worktrees.prepare_new_worktree(agent_id, path, worktree_path, member_spec, meta) do
        {:ok, created} ->
          created_path = created || worktree_path
          {:ok, id, created_path, [{id, path, created_path} | done]}

        {:error, reason} ->
          {:error, failure(id, reason), done}
      end
    else
      {:error, reason} -> {:error, failure(id, reason), done}
    end
  end

  defp failure(member_id, reason), do: {:workspace_worktree_failed, member_id, reason}

  # The member repository's own `.genesis/workers` directory must exist before
  # `git worktree add` (the manager's lazy per-repo init never runs for a member
  # repo that was never a primary repo). Never raises: a failure is reported as
  # this member's create failure.
  defp ensure_workers_dir(path) do
    case WorktreeRetry.mkdir_p_retry(Worktrees.workers_dir(path)) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, {:worktree_create_failed, "mkdir_p failed: #{inspect(reason)}"}}
    end
  end

  @doc """
  The commit ONE member's worktree is created from: the SEEDED commit, else that
  member repository's current HEAD.

  `seeded` is the runtime-only `spec.opts[:workspace_bases]` map a
  continued/merge workspace task carries (`%{member_id => base_sha}`). A seeded
  value is used ONLY when it resolves inside THAT member repository
  (`Git.rev_parse(path, sha <> "^{commit}")`); a sha that does not resolve there
  — a stale commit, or one belonging to a different repository — is IGNORED
  with one `Logger.warning/1` and the member falls back to its HEAD. The answer
  is therefore always the commit the worktree is actually based on, which is
  exactly what `EvoGit.Runtime.Workspace.member_bases/2` reports as `base_sha`.

  Answers `{:ok, sha}` or `{:error, {:worktree_create_failed, message}}` when
  the member has no usable HEAD (the member's own error shape).
  """
  @spec member_base(term(), String.t() | nil, map() | nil) :: {:ok, String.t()} | {:error, term()}
  def member_base(member_id, path, seeded) when is_binary(path) and path != "" do
    case seeded_base(member_id, path, seeded) do
      {:ok, sha} -> {:ok, sha}
      :none -> member_head(path)
    end
  end

  def member_base(_member_id, _path, _seeded),
    do: {:error, {:worktree_create_failed, "no member repository path"}}

  # The seeded base of ONE member when it resolves in THAT member repository, or
  # `:none` (no seed / unusable seed) so the caller falls back to HEAD.
  defp seeded_base(member_id, path, seeded) when is_map(seeded) do
    case Map.get(seeded, member_id) do
      sha when is_binary(sha) and sha != "" ->
        case commit_in_repo(path, sha) do
          {:ok, commit} ->
            {:ok, commit}

          :error ->
            Logger.warning(
              "WorkspaceWorktrees: seeded base #{inspect(sha)} for member " <>
                "#{inspect(member_id)} does not resolve in #{path}; using that " <>
                "member's HEAD instead"
            )

            :none
        end

      _unseeded ->
        :none
    end
  end

  defp seeded_base(_member_id, _path, _seeded), do: :none

  # The COMMIT a sha names inside `path`, or `:error` when it is not a commit
  # there (an unknown sha, a sha of another repository).
  defp commit_in_repo(path, sha) do
    case Git.rev_parse(path, sha <> "^{commit}") do
      {:ok, output} when is_binary(output) ->
        case String.trim(output) do
          "" -> :error
          commit -> {:ok, commit}
        end

      _unavailable ->
        :error
    end
  end

  # The runtime-only per-member seed map of a workspace spec (`:workspace_bases`,
  # read under the atom spelling with the string spelling as a defensive
  # fallback), or `nil`.
  defp seeded_bases(%{opts: opts}) when is_list(opts) do
    case Keyword.get(opts, :workspace_bases) do
      bases when is_map(bases) ->
        bases

      _absent ->
        case List.keyfind(opts, "workspace_bases", 0) do
          {"workspace_bases", bases} when is_map(bases) -> bases
          _none -> nil
        end
    end
  end

  defp seeded_bases(_spec), do: nil

  # The member repository's CURRENT HEAD is the fallback base of that member's
  # worktree — never the task's primary base: members are independent
  # repositories.
  defp member_head(path) do
    case Git.rev_parse(path) do
      {:ok, output} when is_binary(output) ->
        case String.trim(output) do
          "" -> {:error, {:worktree_create_failed, "no HEAD in member repository #{path}"}}
          sha -> {:ok, sha}
        end

      {:error, {_tag, output}} ->
        {:error, {:worktree_create_failed, "HEAD unavailable in #{path}: #{inspect(output)}"}}
    end
  end

  defp member_spec(spec, id, path, base) do
    %{
      spec
      | phylo_node: %PhyloGraphNode{repo: path, base_commit: base, current_commit: base},
        repo_id: id
    }
  end

  # Undoes EXACTLY what one failed `ensure_all/5` created: the git worktree, its
  # registration and the shared branch, per member (the branch is the same name
  # in every repository, so it is always the one that was just created).
  defp destroy_created(done, branch_name) do
    Enum.each(done, fn {_member_id, repo_root, worktree_path} ->
      Worktrees.destroy(repo_root, worktree_path, branch_name)
    end)
  end

  defp destroy_member(workspace, member_id, worktree_path)
       when is_binary(worktree_path) and worktree_path != "" do
    repo_root =
      member_path(workspace, member_id) || Worktrees.repo_root_from_worktree(worktree_path)

    Worktrees.destroy(repo_root, worktree_path, worktree_branch(worktree_path))
  end

  defp destroy_member(_workspace, _member_id, _worktree_path), do: :ok

  defp worktree_branch(worktree_path) do
    case Git.current_branch(worktree_path) do
      {:ok, branch} when is_binary(branch) and branch != "" and branch != "HEAD" -> branch
      _detached_or_gone -> nil
    end
  end

  # --- Workspace facts (tolerant: struct, atom-keyed map or STRING-keyed map) ---

  defp members(workspace) do
    case field(workspace, :members) do
      list when is_list(list) -> list
      _absent -> []
    end
  end

  defp member_id(member) do
    case field(member, :id) do
      id when is_binary(id) and id != "" -> id
      _absent -> nil
    end
  end

  defp member_path(member) do
    case field(member, :path) do
      path when is_binary(path) and path != "" -> path
      _absent -> nil
    end
  end

  defp member_path(workspace, member_id) when is_binary(member_id) do
    workspace
    |> members()
    |> Enum.find_value(fn member ->
      if member_id(member) == member_id, do: member_path(member)
    end)
  end

  defp member_path(_workspace, _member_id), do: nil

  defp workspace_name(workspace) do
    case field(workspace, :name) do
      name when is_binary(name) -> name
      _absent -> nil
    end
  end

  defp field(%{} = map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp field(_workspace, _key), do: nil

  defp pairs(member_worktrees) when is_map(member_worktrees), do: Map.to_list(member_worktrees)
  defp pairs(member_worktrees) when is_list(member_worktrees), do: member_worktrees
  defp pairs(_member_worktrees), do: []

  defp task_number(meta) when is_map(meta), do: Map.get(meta, :task_number)
  defp task_number(_meta), do: nil
end
