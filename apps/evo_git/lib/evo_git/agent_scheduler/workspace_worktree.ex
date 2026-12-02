defmodule EvoGit.AgentScheduler.WorkspaceWorktree do
  @moduledoc """
  The workspace LEVEL worktree: a REAL git worktree of the VCT root repository
  (`EvoGit.VCT.root_dir/0`, i.e. `<data_dir>/vct`) that one workspace agent runs
  in.

  A workspace (`EvoGit.Core.Workspace`) is a group of real member repositories,
  and the workspace surface itself lives in the VCT root repository (its
  materialized `workspaces/<slug>/` tree). A workspace agent therefore cannot
  run inside a member repository: it gets its own worktree of the VCT root at
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>`, whose
  `<worktree>/workspaces/<slug>` directory is the agent's future cwd. Inside
  that directory every REACHED member is a DIRECTORY SYMLINK named by its member
  `id` (pointing at that member's own worktree) plus the workspace's OWN
  `CONTEXT.md` as a regular file, so a later commit lands it on the agent's VCT
  branch. The symlinks are ignored by the VCT root `.gitignore`
  (`workspaces/*/*`), while the `CONTEXT.md` is the one re-included exception.

  Creation REUSES the ordinary single-repo create pipeline
  (`EvoGit.AgentScheduler.Worktrees.prepare_new_worktree/5`) with a
  `repo_id: "vct"` spec, so leftover-ownership cleanup, CoW copying,
  `git worktree add`, the linked-worktree guard and the task-scoped branch name
  are exactly the ordinary ones. Every function is TOTAL: inputs are read
  defensively and every failure is an error tuple (or `:ok`/`false`).
  """

  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.WorktreeRetry
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentScheduler.WorkspaceWorktrees
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace

  @type facts :: %{
          vct_root: String.t(),
          worktree: String.t(),
          workspace_dir: String.t(),
          branch: String.t(),
          base: String.t() | nil,
          slug: String.t()
        }

  @doc """
  The VCT-root worktree path of one agent:
  `<vct_root>/.genesis/workers/worker_T<task_number>_A<task_local_id>`.

  `meta` supplies `:task_number` (the task-scoped naming rule shared with every
  other worktree); `opts[:vct_root]` is the test seam and defaults to
  `EvoGit.VCT.root_dir/0`.
  """
  @spec path(map() | term(), pos_integer() | term(), keyword()) :: String.t()
  def path(meta, task_local_id, opts \\ []) do
    Path.join([
      root_for_path(opts),
      ".genesis/workers",
      WorkspaceWorktrees.worker_name(meta, task_local_id)
    ])
  end

  @doc """
  The agent's workspace directory INSIDE its VCT-root worktree:
  `<worktree>/workspaces/<slug>`.
  """
  @spec workspace_dir(String.t() | term(), String.t() | term()) :: String.t()
  def workspace_dir(worktree, slug) when is_binary(worktree) and is_binary(slug),
    do: Path.join([worktree, "workspaces", slug])

  def workspace_dir(_worktree, _slug), do: ""

  @doc """
  Creates (or reuses) the VCT-root worktree of one workspace agent and prepares
  its `<workspace_dir>`: one directory symlink per member worktree plus the
  workspace's own `CONTEXT.md`.

  `workspace` is a `%EvoGit.Core.Workspace{}` (or its STRING-keyed map) and is
  normalized through `EvoGit.Core.Workspace.from_opts/1`. `spec` is the agent's
  spec and `meta` its scheduler row. `opts`:

    * `:member_worktrees` — the `%{member_id => worktree_path}` map of the
      member worktrees this run created (default `%{}`);
    * `:vct_root` — the VCT root repository (test seam; defaults to
      `EvoGit.VCT.root_dir/0`).

  Steps: ensure `.genesis/` is in the VCT root `.gitignore`, ensure the VCT
  repository has a commit (creating ONE empty initial commit when it has none),
  ensure the workers directory exists, then create the worktree through the
  ordinary create pipeline (or REUSE an existing one), and finally populate the
  workspace directory. Answers `{:ok, facts}` or `{:error, reason}` with an
  inspectable reason per failure class.
  """
  @spec ensure(term(), map(), map(), pos_integer(), keyword()) ::
          {:ok, facts()} | {:error, term()}
  def ensure(workspace, spec, meta, agent_id, opts \\ []) do
    with {:ok, vct_root} <- resolve_vct_root(opts),
         {:ok, workspace} <- resolve_workspace(workspace),
         :ok <- ensure_genesis_ignored(vct_root),
         {:ok, head} <- ensure_head(vct_root),
         :ok <- ensure_workers_dir(vct_root),
         {:ok, branch, worktree, base} <-
           prepare_worktree(spec, meta, agent_id, vct_root, head),
         {:ok, workspace_dir} <- prepare_workspace_dir(workspace, worktree, vct_root, opts) do
      {:ok,
       %{
         vct_root: vct_root,
         worktree: worktree,
         workspace_dir: workspace_dir,
         branch: branch,
         base: base,
         slug: workspace.slug
       }}
    end
  end

  @doc """
  Removes ONLY the VCT-root worktree named by `facts` — never its branch: the
  branch carries the workspace `CONTEXT.md` commits and is part of the
  deliverable.

  The worktree is destroyed only when it is a STRICT descendant of
  `<vct_root>/.genesis/workers`; anything else (the VCT root itself, an
  ancestor, a member repository) is refused with ONE warning. `git worktree
  remove --force` is tried first and `File.rm_rf/1` is the fallback; the
  registration is pruned afterwards. TOTAL: always `:ok`.
  """
  @spec destroy(facts() | map() | term(), keyword()) :: :ok
  def destroy(facts, opts \\ []) do
    worktree = fact(facts, :worktree)
    vct_root = resolve_destroy_root(fact(facts, :vct_root), opts)

    case destroyable_worktree(worktree, vct_root) do
      {:ok, worktree, vct_root} ->
        remove_worktree(worktree, vct_root)

      :refuse ->
        Logger.warning(
          "WorkspaceWorktree: refusing to remove worktree #{inspect(worktree)}: " <>
            "it is not under #{inspect(workers_root(vct_root))}"
        )

        :ok

      :no_worktree ->
        :ok
    end
  end

  @doc """
  Whether `path` is an existing directory (the worktree is present).
  """
  @spec exist?(String.t() | term()) :: boolean()
  def exist?(path) when is_binary(path) and path != "", do: File.dir?(path)
  def exist?(_path), do: false

  @doc """
  The restart-teardown guard predicate: `true` when a worktree teardown path
  must NEVER be destroyed because it belongs to the VCT framework repository
  itself — the VCT root, an ANCESTOR of the VCT root (e.g. the data dir), or
  anything under `<vct_root>/.genesis` that is not an agent worktree under
  `<vct_root>/.genesis/workers`.

  `false` for the agent worktrees themselves and for anything outside the VCT
  tree. TOTAL: a non-binary path is `false`; `opts[:vct_root]` is the test seam
  (arity 1 defaults to `EvoGit.VCT.root_dir/0`).
  """
  @spec framework_root?(String.t() | term(), keyword()) :: boolean()
  def framework_root?(path, opts \\ [])

  def framework_root?(path, _opts) when not is_binary(path), do: false
  def framework_root?(path, _opts) when path == "", do: false

  def framework_root?(path, opts) do
    case resolve_vct_root(opts) do
      {:ok, vct_root} -> framework_path?(Path.expand(path), Path.expand(vct_root))
      {:error, _reason} -> false
    end
  end

  # --- ensure/5 steps ---

  defp resolve_vct_root(opts) do
    root =
      case Keyword.get(opts, :vct_root) do
        nil -> EvoGit.VCT.root_dir()
        value -> value
      end

    case root do
      root when is_binary(root) and root != "" -> {:ok, root}
      value -> {:error, {:vct_root_unavailable, value}}
    end
  end

  defp resolve_workspace(workspace) do
    case Workspace.from_opts(workspace) do
      %Workspace{slug: slug} = workspace when is_binary(slug) and slug != "" ->
        {:ok, workspace}

      %Workspace{} = workspace ->
        {:error, {:workspace_unresolvable, workspace}}

      nil ->
        {:error, {:workspace_unresolvable, workspace}}
    end
  end

  # The VCT root `.gitignore` must list `.genesis/` as its own trimmed line.
  # Every existing line is preserved byte-for-byte; the file is written only
  # when the line is missing, and its trailing newline is kept/repaired.
  defp ensure_genesis_ignored(vct_root) do
    path = Path.join(vct_root, ".gitignore")

    case File.read(path) do
      {:ok, content} -> maybe_append_genesis(path, content)
      {:error, :enoent} -> write_gitignore(path, ".genesis/\n")
      {:error, reason} -> gitignore_error(path, reason)
    end
  end

  defp maybe_append_genesis(path, content) do
    if Enum.any?(String.split(content, "\n"), &(String.trim(&1) == ".genesis/")) do
      :ok
    else
      write_gitignore(path, with_genesis_line(content))
    end
  end

  defp with_genesis_line(""), do: ".genesis/\n"

  defp with_genesis_line(content) do
    if String.ends_with?(content, "\n") do
      content <> ".genesis/\n"
    else
      content <> "\n.genesis/\n"
    end
  end

  defp write_gitignore(path, content) do
    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> gitignore_error(path, reason)
    end
  end

  defp gitignore_error(path, reason) do
    Logger.warning("WorkspaceWorktree: cannot update #{path}: #{inspect(reason)}")
    {:error, {:vct_gitignore_failed, path, reason}}
  end

  # The VCT repository needs at least one commit before a worktree can be
  # created from its HEAD. The repository itself ALREADY exists (the VCT child
  # ensures it at boot), so `git init` is never run here.
  defp ensure_head(vct_root) do
    case head_sha(vct_root) do
      {:ok, sha} ->
        {:ok, sha}

      :error ->
        Git.run(["commit", "--allow-empty", "-m", "vct: initialize workspace tree"], vct_root)

        case head_sha(vct_root) do
          {:ok, sha} ->
            {:ok, sha}

          :error ->
            {:error, {:vct_not_initialized, :no_commit_after_empty_commit}}
        end
    end
  end

  defp head_sha(repo_root) do
    case Git.rev_parse(repo_root) do
      {:ok, output} when is_binary(output) ->
        case String.trim(output) do
          "" -> :error
          sha -> {:ok, sha}
        end

      _unavailable ->
        :error
    end
  end

  defp ensure_workers_dir(vct_root) do
    case WorktreeRetry.mkdir_p_retry(Worktrees.workers_dir(vct_root)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "WorkspaceWorktree: cannot create #{Worktrees.workers_dir(vct_root)}: " <>
            inspect(reason)
        )

        {:error, {:workspace_workers_dir_failed, reason}}
    end
  end

  # Reuses an existing VCT-root worktree untouched; otherwise creates it through
  # the ORDINARY single-repo pipeline with a `repo_id: "vct"` spec (which also
  # skips the primary-only init script).
  defp prepare_worktree(spec, meta, agent_id, vct_root, head) do
    case Store.get_agent_state(agent_id) do
      {:ok, %{task_local_id: task_local_id}} when is_integer(task_local_id) ->
        branch = Worktrees.branch_for(meta, task_local_id, spec)
        worktree = path(meta, task_local_id, vct_root: vct_root)

        if existing_worktree?(worktree) do
          {:ok, branch, worktree, head_sha(worktree) |> with_fallback(head)}
        else
          create_worktree(spec, meta, agent_id, vct_root, worktree, branch, head)
        end

      _missing_or_incomplete_row ->
        {:error, {:agent_state_missing, agent_id}}
    end
  end

  defp existing_worktree?(worktree) do
    File.dir?(worktree) and File.exists?(Path.join(worktree, ".git"))
  end

  defp with_fallback({:ok, sha}, _head), do: sha
  defp with_fallback(:error, head), do: head

  defp create_worktree(spec, meta, agent_id, vct_root, worktree, branch, head) do
    vct_spec = vct_spec(spec, vct_root, head)

    case Worktrees.prepare_new_worktree(agent_id, vct_root, worktree, vct_spec, meta) do
      {:ok, created} ->
        {:ok, branch, created || worktree, head}

      {:error, reason} ->
        Logger.warning(
          "WorkspaceWorktree: cannot create VCT-root worktree #{worktree}: " <>
            inspect(reason)
        )

        {:error, {:workspace_worktree_failed, reason}}
    end
  end

  # The spec the create pipeline runs on: pinned to the VCT root repository and
  # to its HEAD, with a non-primary `repo_id` so the primary-only init script
  # never runs.
  defp vct_spec(spec, vct_root, head) do
    %{
      spec
      | repo_id: "vct",
        phylo_node: %PhyloGraphNode{
          repo: vct_root,
          base_commit: head,
          current_commit: head
        }
    }
  end

  # --- workspace directory ---

  defp prepare_workspace_dir(workspace, worktree, vct_root, opts) do
    workspace_dir = workspace_dir(worktree, workspace.slug)

    with :ok <- ensure_dir(workspace_dir),
         :ok <- link_members(workspace_dir, Keyword.get(opts, :member_worktrees)),
         :ok <- copy_context_md(workspace, workspace_dir, vct_root) do
      {:ok, workspace_dir}
    end
  end

  defp ensure_dir(path) do
    case File.mkdir_p(path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("WorkspaceWorktree: cannot create #{path}: #{inspect(reason)}")
        {:error, {:workspace_dir_failed, path, reason}}
    end
  end

  # One DIRECTORY SYMLINK per member worktree, named by member `id`. A stale
  # entry at that name is removed first — a symlink is removed with `File.rm/1`
  # (never following it), a directory with `File.rm_rf/1` — so the member
  # worktree itself is never touched.
  defp link_members(workspace_dir, member_worktrees) do
    member_worktrees
    |> pairs()
    |> Enum.reduce_while(:ok, fn {member_id, target}, :ok ->
      case link_member(workspace_dir, member_id, target) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp link_member(_workspace_dir, _member_id, target)
       when not is_binary(target) or target == "",
       do: :ok

  defp link_member(_workspace_dir, member_id, _target)
       when not is_binary(member_id) or member_id == "",
       do: :ok

  defp link_member(workspace_dir, member_id, target) do
    link_path = Path.join(workspace_dir, member_id)

    with :ok <- remove_stale_entry(link_path),
         :ok <- File.ln_s(Path.expand(target), link_path) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "WorkspaceWorktree: cannot link member #{inspect(member_id)} at " <>
            "#{link_path}: #{inspect(reason)}"
        )

        {:error, {:workspace_symlink_failed, member_id, reason}}
    end
  end

  # Removes whatever currently sits at `path` WITHOUT following a symlink.
  defp remove_stale_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: type}} when type in [:symlink, :regular] -> File.rm(path)
      {:ok, _stat} -> rm_rf(path)
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp rm_rf(path) do
    case File.rm_rf(path) do
      {:ok, _removed} -> :ok
      {:error, reason, _file} -> {:error, reason}
    end
  end

  # The workspace's own CONTEXT.md is COPIED (a regular file, never a symlink)
  # so a later commit lands it on the agent's VCT branch. Source: the
  # workspace's materialized directory when it has one, else the VCT tree's own
  # `workspaces/<slug>/CONTEXT.md`. An unreadable source writes nothing.
  defp copy_context_md(workspace, workspace_dir, vct_root) do
    case File.read(context_source(workspace, vct_root)) do
      {:ok, content} -> write_context_md(Path.join(workspace_dir, "CONTEXT.md"), content)
      {:error, _reason} -> :ok
    end
  end

  defp context_source(%Workspace{path: path}, _vct_root)
       when is_binary(path) and path != "",
       do: Path.join(path, "CONTEXT.md")

  defp context_source(%Workspace{slug: slug}, vct_root),
    do: Path.join([vct_root, "workspaces", slug, "CONTEXT.md"])

  defp write_context_md(path, content) do
    if context_up_to_date?(path, content) do
      :ok
    else
      with :ok <- remove_stale_entry(path),
           :ok <- File.write(path, content) do
        :ok
      else
        {:error, reason} ->
          Logger.warning("WorkspaceWorktree: cannot write #{path}: #{inspect(reason)}")
          {:error, {:workspace_context_failed, path, reason}}
      end
    end
  end

  defp context_up_to_date?(path, content) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> File.read(path) == {:ok, content}
      _missing_or_not_regular -> false
    end
  end

  # --- destroy/2 ---

  defp resolve_destroy_root(facts_root, opts) do
    case facts_root do
      root when is_binary(root) and root != "" -> root
      _absent -> root_for_path(opts)
    end
  end

  defp destroyable_worktree(worktree, vct_root)
       when is_binary(worktree) and worktree != "" and is_binary(vct_root) and vct_root != "" do
    if strict_descendant?(worktree, Path.join(vct_root, ".genesis/workers")) do
      {:ok, Path.expand(worktree), vct_root}
    else
      :refuse
    end
  end

  defp destroyable_worktree(_worktree, _vct_root), do: :no_worktree

  defp workers_root(root), do: Path.join(root, ".genesis/workers")

  defp remove_worktree(worktree, vct_root) do
    case Git.run(["worktree", "remove", "--force", worktree], vct_root) do
      {:ok, _output} -> :ok
      {:error, _reason} -> rm_rf(worktree)
    end

    Git.run(["worktree", "prune"], vct_root)
    :ok
  end

  # --- framework root predicate ---

  defp framework_path?(path, vct_root) do
    genesis_root = Path.join(vct_root, ".genesis")
    workers_root = Path.join(genesis_root, "workers")

    cond do
      path == vct_root -> true
      strict_descendant?(vct_root, path) -> true
      under?(path, genesis_root) and not strict_descendant?(path, workers_root) -> true
      true -> false
    end
  end

  defp under?(path, parent), do: path == parent or strict_descendant?(path, parent)

  # `path` is a STRICT descendant of `parent` (expanded; an equal path, an
  # ancestor or a `..`-escaping relative result is not).
  defp strict_descendant?(path, parent) when is_binary(path) and is_binary(parent) do
    expanded = Path.expand(path)
    expanded_parent = Path.expand(parent)
    relative = Path.relative_to(expanded, expanded_parent)

    relative != expanded and relative != "" and relative != "." and
      relative != ".." and not String.starts_with?(relative, "../")
  end

  defp strict_descendant?(_path, _parent), do: false

  # --- helpers ---

  defp root_for_path(opts) do
    case Keyword.get(opts, :vct_root) do
      root when is_binary(root) and root != "" -> root
      _absent -> EvoGit.VCT.root_dir()
    end
  end

  defp pairs(member_worktrees) when is_map(member_worktrees), do: Map.to_list(member_worktrees)
  defp pairs(member_worktrees) when is_list(member_worktrees), do: member_worktrees
  defp pairs(_member_worktrees), do: []

  defp fact(map, key) when is_map(map) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp fact(_map, _key), do: nil
end
