defmodule EvoGit.Agent.SubagentProcessing do
  @moduledoc """
  Subagent call processing for the agent loop.

  Handles building subagent specs from tool calls, spawning subagents
  through the scheduler, merging results back (via `EvoGit.Agent.ContextMerge`,
  which is ownership-aware for `CONTEXT.md` conflicts), and formatting the
  output for the LLM context.

  ## A WORKSPACE parent merges PER MEMBER, never in its view directory

  A parent running as a WRITABLE WORKSPACE run (`%State{workspace: facts}`) sits
  in a VIEW directory of member symlinks, not a git repository, so the same-repo
  merge step below never runs git in the view directory. Its children commit
  into EACH MEMBER'S own repository, so the batch is collected by
  `EvoGit.AgentScheduler.WorkspaceMerge`: for every member a child actually
  changed, the child's commit in that member is merged into the PARENT'S
  worktree of the SAME member, one repository at a time, and the merged
  per-member HEADs are recorded for the run's report.

  ## A TASK PAUSE freezes the batch — it never completes it

  When the scheduler answers the spawn with `{:freeze, :task_pause}` the task is
  pausing, so NOTHING is finished here: this function returns `{:pause, state}`
  with the state it was given (no tool results, no merge, no commit sync, no
  usage). A pause is a SNAPSHOT of the whole agent tree — a parent blocked on a
  batch is parked with its durable in-flight batch marker (`pending_tool_batch`)
  intact, so a resumed parent rebuilds/waits on the restored children instead of
  seeing a fabricated "results" for calls that never completed.

  ## Usage

  Called from the agent loop when processing subagent tool calls:

      {indexed_subagent_results, merge_message, usage} =
        EvoGit.Agent.SubagentProcessing.process_subagent_calls(
          indexed_subagent_calls,
          state,
          sync_commit_fn: &sync_current_commit_after_tools/1
        )

  or, when the task is pausing:

      {:pause, %EvoGit.Agent.State{}} =
        EvoGit.Agent.SubagentProcessing.process_subagent_calls(
          indexed_subagent_calls,
          state,
          sync_commit_fn: &sync_current_commit_after_tools/1
        )
  """

  alias EvoGit.Agent.ContextMerge
  alias EvoGit.Agent.ContextMerge.Report
  alias EvoGit.Agent.State
  alias EvoGit.Agent.Result
  alias EvoGit.Agent.SubagentSchemas
  alias EvoGit.Agent.Usage
  alias EvoGit.Agent.WorkspaceScope
  alias EvoGit.AgentScheduler
  alias EvoGit.AgentScheduler.WorkspaceMerge
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Adapters.Git
  alias EvoGit.Platform

  @doc """
  Processes subagent tool calls: spawns subagents, merges results.
  Returns `{indexed_results, merge_message, usage}` — or `{:pause, state}` when a
  TASK PAUSE froze the batch (see the moduledoc: the input state comes back
  unchanged, with no results, no merge and no usage).

  ## Options

    * `:sync_commit_fn` — callback `fn(state)` for syncing commit after tool execution (required)
    * `:spawn_sub_agents_fun` — the spawn seam, `fn(specs, timeout) -> results`.
      Defaults to `&EvoGit.AgentScheduler.spawn_sub_agents/2` read at CALL time, so
      an un-seamed run is byte-identical to production while a test can answer
      `{:freeze, :task_pause}` (or an error) without a live scheduler.
  """
  @spec process_subagent_calls(
          indexed_calls :: [{map(), non_neg_integer()}],
          state :: State.t(),
          opts :: keyword()
        ) ::
          {list(), String.t() | nil, Usage.t()}
          | {:pause, State.t()}
  def process_subagent_calls([], _state, opts) when is_list(opts), do: {[], nil, Usage.zero()}

  def process_subagent_calls(indexed_calls, state, opts) when is_list(opts) do
    sync_commit_fn = Keyword.fetch!(opts, :sync_commit_fn)

    spawn_fun =
      Keyword.get(opts, :spawn_sub_agents_fun) ||
        (&EvoGit.AgentScheduler.spawn_sub_agents/2)

    # Validate calls: separate valid from those missing required 'path' argument.
    # Invalid calls get immediate error results fed back to the LLM so it can correct them.
    {valid_calls, invalid_results} = split_valid_subagent_calls(indexed_calls)

    {specs_with_index, path_error_results} = build_specs_and_errors(valid_calls, state)
    subagent_specs = Enum.map(specs_with_index, fn {_index, spec} -> spec end)

    # The parent agent commits its pending changes before spawning subagents.
    # Runs in the agent process (this process), using Process.get(:repo_path).
    EvoGit.AgentScheduler.Dispatch.commit_pending_in_worktree()

    results = spawn_fun.(subagent_specs, :infinity)

    case results do
      # A TASK PAUSE frozen the batch: no call completed, so this is a PAUSE, not
      # an error and not a completion. The input state is returned UNCHANGED — the
      # caller keeps its in-flight batch marker, appends nothing and merges
      # nothing; a task resume rebuilds/waits on the restored children.
      {:freeze, :task_pause} ->
        {:pause, state}

      results ->
        process_spawn_results(
          results,
          specs_with_index,
          valid_calls,
          path_error_results,
          invalid_results,
          state,
          sync_commit_fn
        )
    end
  end

  # The pre-pause body: scheduler errors become per-subagent error results, and a
  # result list is merged/formatted as usual.
  defp process_spawn_results(
         results,
         specs_with_index,
         valid_calls,
         path_error_results,
         invalid_results,
         %State{} = state,
         sync_commit_fn
       ) do
    # Handle scheduler errors (e.g. scheduler paused) — spawn_sub_agents returns
    # {:error, reason} instead of a results list. Convert to per-subagent error
    # results so the parent agent gets a clear message.
    if match?({:error, _}, results) do
      all_results =
        scheduler_error_results(valid_calls, results, path_error_results, invalid_results)

      {all_results, nil, Usage.zero()}
    else
      # The parent's repo identity is owned by `%State{}` (P2) — no ETS read.
      parent_repo_id = state.repo_id

      # Separate mergeable children from results that committed somewhere OTHER
      # than the parent's repository. "Same repo" means the child's repo id
      # equals the parent's repo id — everything a parent can spawn today.
      {children, cross_repo_details} =
        collect_mergeable_results(specs_with_index, results, parent_repo_id)

      cross_repo_note = build_cross_repo_note(cross_repo_details)

      indexed_results = build_indexed_results(valid_calls, results, state)

      # Accumulate subagent usages for task-level token tracking
      subagent_usage = accumulate_subagent_usages(results)

      all_results = indexed_results ++ path_error_results ++ Enum.reverse(invalid_results)

      # `:repo_path` is read INSIDE `maybe_merge_results/8`, on the ordinary
      # (same-repo) branch only: a WORKSPACE parent's cwd is a VIEW directory
      # (never a repository) and its batch is collected per member, so it never
      # depends on that process-dictionary value.
      maybe_merge_results(
        state,
        children,
        workspace_children(specs_with_index, results),
        all_results,
        cross_repo_note,
        cross_repo_details,
        sync_commit_fn,
        subagent_usage
      )
    end
  end

  # The merge step of a batch of same-repo children.
  #
  # A WORKSPACE parent merges PER MEMBER instead (its cwd is a VIEW directory of
  # member symlinks, never a git repository, so running git here would target
  # the view directory): `merge_workspace_children/4` collects every child's
  # per-member commits into the PARENT's worktree of that member. Its repo path
  # is read ONLY on the ordinary branch below, so a workspace parent never
  # depends on `:repo_path`.
  defp maybe_merge_results(
         %State{} = state,
         children,
         workspace_children,
         all_results,
         cross_repo_note,
         cross_repo_details,
         sync_commit_fn,
         subagent_usage
       ) do
    if workspace_parent?(state) do
      merge_workspace_children(
        state,
        workspace_children,
        all_results,
        sync_commit_fn,
        subagent_usage
      )
    else
      repo_path = Process.get(:repo_path) || raise "Missing repo_path in process dictionary"

      # ONE merge report drives both the LLM note and branch cleanup.
      report = perform_merge(repo_path, children, state.node_path || "./")

      merge_message = build_merge_message(report, children, cross_repo_note, cross_repo_details)

      # Only branches whose work actually landed in HEAD are deleted.
      delete_merged_branches(report, repo_path)

      # Sync current_commit after subagents complete (parent worktree state may have changed)
      sync_commit_fn.(state)

      {all_results, merge_message, subagent_usage}
    end
  end

  # The WORKSPACE half of the merge step: every completed child's PER-MEMBER
  # commits are merged into the parent's worktree of that same member
  # (`EvoGit.AgentScheduler.WorkspaceMerge`), one repository at a time, and the
  # merged HEADs are recorded for the run's report.
  #
  # The parent's checkpoint is synced ONLY when something actually merged (its
  # HEAD is the PRIMARY member's worktree), so a batch that changed nothing
  # keeps the pre-batch behaviour: no git call, no note.
  defp merge_workspace_children(
         %State{} = state,
         children,
         all_results,
         sync_commit_fn,
         subagent_usage
       ) do
    outcomes =
      WorkspaceMerge.merge_children(
        Map.get(state, :member_worktrees) || %{},
        children,
        parent_node_path: state.node_path || "./"
      )

    WorkspaceMerge.record_member_commits(outcomes)
    if map_size(outcomes) > 0, do: sync_commit_fn.(state)

    {all_results, WorkspaceMerge.format_note(outcomes), subagent_usage}
  end

  # The children of a batch that carry PER-MEMBER commits — the workspace
  # counterpart of `collect_mergeable_results/3`. A child that failed, was
  # paused, or produced no commit contributes nothing; each child keeps its
  # spawn index, node path, branch and member commit map.
  defp workspace_children(specs_with_index, results) do
    specs_with_index
    |> Enum.zip(results)
    |> Enum.flat_map(fn {{index, spec}, result} ->
      case result do
        {:ok, %Result{member_commits: %{} = member_commits} = completed}
        when map_size(member_commits) > 0 ->
          [
            %{
              index: index,
              node_path: spec.context_node.path,
              agent_module: spec.agent_module,
              objective: spec.objective,
              branch: completed.branch,
              member_commits: member_commits
            }
          ]

        _other ->
          []
      end
    end)
  end

  # `true` for a WORKSPACE parent (its state carries non-empty workspace facts).
  defp workspace_parent?(%State{} = state) do
    case Map.get(state, :workspace) do
      %{} = workspace -> map_size(workspace) > 0
      _absent -> false
    end
  end

  @doc """
  Builds AgentSpec structs from subagent tool calls.

  Resolves the request against the parent's OWN repository (a relative path, or
  an absolute one inside that repository), loads context nodes, and creates
  specs suitable for the scheduler.

  A **workspace** parent (`state.workspace`) resolves every request against its
  OWN member roster instead (see `EvoGit.Agent.WorkspaceScope` and
  `docs/workspace-model.md` §3): `"./<member-id>/…"` scopes a child to that
  member (its context node is loaded against that member's worktree, with the
  member prefix stripped), while `"./"` — or any path not under a member id —
  scopes it to every member of the parent, and each child's spec carries the
  inherited `:workspace` facts.

  Returns a list where each element is either an `%AgentSpec{}` (for valid calls)
  or `{:error, {call, index, error_message}}` (for calls with unresolvable paths).
  """
  @spec build_subagent_specs(
          indexed_calls :: [{map(), non_neg_integer()}],
          state :: State.t()
        ) :: [AgentSpec.t() | {:error, {map(), non_neg_integer(), String.t()}}]
  def build_subagent_specs(indexed_calls, state) when is_list(indexed_calls) do
    # Every value below is read from the OWNED `%State{}` — repo identity,
    # selection identity, archive flag and the parent's live commit. The
    # `:evogit_sched_meta` spec is registration metadata used only for the
    # original spawn opts.
    repo_path = Process.get(:repo_path) || raise "Missing repo_path in process dictionary"
    parent_repo_id = state.repo_id

    # Subagents inherit the rendered repo-notes block (markdown text) from the
    # parent — the root agent already rendered it from the primary repo tree,
    # so subagents render it in their own context without re-detection.
    repo_notes = state.repo_notes

    # Thread the parent's resolved per-task tmpdir (set by the parent's Runner
    # via `EvoGit.TaskTmpdir.put_current/1`) into every child spec so the child
    # Runner re-installs the SAME dir instead of computing it from its own repo.
    # This keeps the dir rooted at the TASK's primary repo at every level; for
    # `:system`/`:custom` the threaded value is identical at every level. `nil`
    # (e.g. direct/test callers) leaves the child to compute it.
    task_tmpdir = EvoGit.TaskTmpdir.current()
    model_opts = inherited_model_opts(state.agent_id, state)
    # The VCT location facts every child inherits: the canonical point and the
    # read-only linked-project roster. `[]` for an agent carrying neither, so an
    # ordinary child spec stays byte-identical.
    location_opts = location_child_opts(state)
    # A WORKSPACE parent delegates by MEMBER: its own workspace facts (already
    # restricted to the members IT may touch) are the whole scope a child can be
    # given, narrowed further by the path it is requested at. `nil` for every
    # ordinary agent, whose child specs stay byte-identical.
    workspace = WorkspaceScope.facts(state)

    Enum.map(indexed_calls, fn {call, index} ->
      name = ReqLLM.ToolCall.name(call)
      args = ReqLLM.ToolCall.args_map(call)
      mod = SubagentSchemas.subagent_module_for(name, state.agent_module.subagent_modules())
      raw_path = Map.get(args, "path")
      objective = Map.get(args, "objective")

      commit_id =
        case Map.get(args, "commit_id") do
          "" -> nil
          v -> v
        end

      case resolve_child_scope(state, workspace, raw_path, repo_path, parent_repo_id) do
        {:ok, scope} ->
          # If the LLM passed a file path, use its parent directory instead.
          path = child_node_path(scope)

          sub_context_node = ContextNode.load(path, scope.node_repo, scope.node_repo_id)

          case build_child_phylo_node(state, scope, commit_id, repo_path) do
            {:ok, sub_phylo_node} ->
              AgentSpec.new(
                sub_context_node,
                sub_phylo_node,
                mod,
                objective,
                Keyword.merge(
                  model_opts,
                  location_opts ++
                    workspace_child_opts(scope) ++
                    [
                      repo_id: scope.repo_id,
                      repo_notes: repo_notes,
                      archive: state.archive,
                      persistent_state: state.persistent_state,
                      task_tmpdir: task_tmpdir,
                      # Spawn FACT: the parent TURN that issued this batch. It is
                      # the same turn the pre-batch `pending_tool_batch.turn`
                      # marker carries, so a durable child row lines up with the
                      # parent's checkpoint that later CLEARS that batch. A
                      # directly-built spec (a re-attach, a test) simply has no
                      # `:spawn_turn`.
                      spawn_turn: state.turn
                    ]
                )
              )

            {:error, error_msg} ->
              {:error, {call, index, error_msg}}
          end

        {:error, error_msg} ->
          {:error, {call, index, error_msg}}
      end
    end)
  end

  # The VCT location spec opts a child inherits from its parent: the canonical
  # point and the read-only linked-project roster. `[]` when the parent carries
  # neither, so an ordinary agent's child specs stay byte-identical.
  defp location_child_opts(%State{} = state) do
    case Map.get(state, :vct_point) do
      point when is_binary(point) and point != "" ->
        [
          vct_point: point,
          linked_roots: Map.get(state, :linked_roots) || [],
          linked_missing: Map.get(state, :linked_missing) || []
        ]

      _no_point ->
        []
    end
  end

  # The workspace spec opts a child inherits from a WORKSPACE parent: the parent's
  # own facts, RESTRICTED to the members the child reaches (order and stored
  # `"role"` preserved). The workspace runtime computes the child's own member
  # worktrees and view directory FROM this map — no path is computed here — and
  # `[]` keeps every ordinary child's spec opts byte-identical.
  defp workspace_child_opts(%{workspace: %{} = workspace}), do: [workspace: workspace]
  defp workspace_child_opts(_scope), do: []

  # Resolves ONE subagent call to the repository/node its child is born on.
  #
  # An ORDINARY parent resolves the request with `resolve_subagent_path/3`, which
  # stays inside its own repository: the child's context node is loaded against
  # the parent's worktree (`repo_path`) and its repo id is the parent's.
  #
  # A WORKSPACE parent resolves the request against its OWN workspace instead:
  # the reached members, the base directory the child's context node is loaded
  # against (that member's worktree for a single-member scope, the parent's view
  # directory otherwise) and the restricted workspace facts the child inherits.
  # The spec `repo_id` stays the PARENT's so `Dispatch.resolve_agent_repo_root/2`
  # keeps its existing branches; only the context node and the workspace facts
  # change (`docs/workspace-model.md` §3).
  defp resolve_child_scope(_state, nil, raw_path, repo_path, parent_repo_id) do
    case resolve_subagent_path(raw_path, repo_path, parent_repo_id) do
      {:ok, target_repo_id, target_repo_root, resolved_rel_path} ->
        {:ok,
         %{
           repo_id: target_repo_id,
           node_repo: target_repo_root,
           node_check_repo: target_repo_root,
           node_repo_id: target_repo_id,
           node_path: resolved_rel_path,
           workspace: nil,
           member_id: nil,
           same_repo?: true
         }}

      {:error, error_msg} ->
        {:error, error_msg}
    end
  end

  defp resolve_child_scope(
         state,
         %{} = workspace,
         raw_path,
         repo_path,
         parent_repo_id
       )
       when is_map(state) do
    view_dir = Map.get(state, :workspace_view) || repo_path

    member_worktrees =
      case Map.get(state, :member_worktrees) do
        %{} = map -> map
        _ -> %{}
      end

    with {:ok, rel_path} <-
           WorkspaceScope.request_path(workspace, raw_path, view_dir, member_worktrees),
         {reached, node_path} <- WorkspaceScope.reach(workspace, rel_path),
         {:ok, member_id, node_repo, node_path} <-
           WorkspaceScope.member_node(reached, node_path, member_worktrees, view_dir) do
      {:ok,
       %{
         repo_id: parent_repo_id,
         node_repo: node_repo,
         node_check_repo: node_repo,
         node_repo_id: member_id || parent_repo_id,
         node_path: node_path,
         workspace: WorkspaceScope.restrict(workspace, reached),
         member_id: member_id,
         same_repo?: true
       }}
    else
      {:error, :outside_workspace} ->
        {:error, WorkspaceScope.outside_message(workspace, raw_path)}

      {:error, {:missing_member_worktree, member_id}} ->
        {:error, WorkspaceScope.missing_worktree_message(member_id)}
    end
  end

  # If the LLM passed a file path, use its parent directory instead.
  defp child_node_path(%{node_check_repo: check_repo, node_path: node_path}) do
    if File.regular?(Path.join(check_repo, node_path)) do
      node_path |> Path.dirname() |> ContextNode.normalize_relpath()
    else
      node_path
    end
  end

  # The phylo node of a child spec.
  #
  # A WORKSPACE child scoped to ONE member is born on that MEMBER's current
  # worktree HEAD: a member is an ordinary repository with its own git database,
  # so the parent's commit never exists in it (and a multi-member workspace has no
  # commit of its own at all). Every other child — a MULTI-member workspace child
  # and an ordinary same-repo child — is born on the parent's own worktree and
  # live commit.
  defp build_child_phylo_node(state, %{member_id: member_id} = scope, commit_id, repo_path) do
    if is_binary(member_id) do
      build_member_phylo_node(scope.node_repo, member_id, commit_id)
    else
      build_subagent_phylo_node(commit_id, repo_path, state)
    end
  end

  # A single-member workspace child is based on its member's worktree HEAD, with a
  # user-supplied commit id validated IN that member — the same-repo rule, applied
  # to the member's repository instead of the parent's.
  defp build_member_phylo_node(worktree, member_id, commit_id) do
    if commit_id do
      case Git.rev_parse(worktree, commit_id) do
        {:ok, _sha} ->
          {:ok,
           %PhyloGraphNode{repo: worktree, base_commit: commit_id, current_commit: commit_id}}

        {:error, error} ->
          {:error,
           "Error: The specified commit ID '#{commit_id}' does not exist in workspace member '#{member_id}'. Please verify the commit SHA is correct and exists in that member's git history." <>
             git_error_detail(error)}
      end
    else
      case Git.rev_parse(worktree) do
        {:ok, head} ->
          {:ok, %PhyloGraphNode{repo: worktree, base_commit: head, current_commit: head}}

        {:error, error} ->
          {:error,
           "Error: workspace member '#{member_id}' has no usable git worktree at #{worktree}. Report this to the user instead of retrying." <>
             git_error_detail(error)}
      end
    end
  end

  # Inherit the full effective selection, but only a locked choice is explicit:
  # unlocked inheritance is a fallback so each spawn still consults the script.
  # The parent's selection/lock identity is read from the OWNED `%State{}`; the
  # `:evogit_sched_meta` spec is registration metadata that only supplies the
  # original spawn opts for older shapes.
  # Omit an absent canonical selection: model_spec: nil is an explicit invalid
  # choice to the scheduler, not a request to inherit the legacy model id.
  defp inherited_model_opts(agent_id, %State{} = parent) do
    parent_spec =
      case AgentScheduler.Store.get_sched_meta(agent_id) do
        {:ok, meta} -> Map.get(meta, :spec) || %{}
        :error -> %{}
      end

    parent_opts = Map.get(parent_spec, :opts, [])

    selection =
      Map.get(parent, :model_spec) || Map.get(parent_spec, :model_spec) ||
        Keyword.get(parent_opts, :model_spec) || Keyword.get(parent_opts, :default_model_spec)

    locked? =
      Map.get(parent, :model_id_locked) == true or
        Keyword.get(parent_opts, :model_id_locked, false) == true

    opts = [model_id: Map.get(parent, :model_id), model_id_locked: locked?]

    if is_nil(selection) do
      opts
    else
      key = if locked?, do: :model_spec, else: :default_model_spec
      Keyword.put(opts, key, selection)
    end
  end

  @doc """
  Resolves a raw path to a tuple of `{:ok, repo_id, repo_root, relative_path}` or
  `{:error, error_message}`.

  A relative path stays within the parent agent's repository and carries the
  PARENT's repo id (`parent_repo_id`). An absolute path is accepted only when it
  lies INSIDE that same repository root (it then resolves to the same repo id
  and a repository-relative node path); anything else answers an error message
  the LLM can self-correct from.

  """
  @spec resolve_subagent_path(
          raw_path :: String.t() | nil,
          repo_path :: String.t(),
          parent_repo_id :: String.t()
        ) :: {:ok, String.t(), String.t(), String.t()} | {:error, String.t()}
  def resolve_subagent_path(raw_path, repo_path, parent_repo_id) do
    if Platform.absolute_path?(raw_path) do
      case repo_match_root(repo_path, raw_path) do
        {:ok, rel_path} ->
          {:ok, parent_repo_id, repo_path, rel_path}

        :not_in_repo ->
          {:error,
           "Absolute path '#{raw_path}' is not within the agent's repository (#{repo_path})." <>
             " Hint: verify the path is correct, or pass a repository-relative path."}
      end
    else
      # Relative path — same repo as parent, so it carries the PARENT's repo id
      normalized = ContextNode.normalize_relpath(raw_path)
      {:ok, parent_repo_id, repo_path, normalized}
    end
  end

  # Checks if an absolute path is under a given repo root.
  # Returns {:ok, relative_path} or :not_in_repo.
  defp repo_match_root(root, abs_path) when is_binary(root) and is_binary(abs_path) do
    # Normalize separators to `/` so backslash-form UNC roots (the Windows
    # representation of WSL-shared-folder paths) relativize identically on
    # every host (`Path.relative_to/2` treats `\` as a literal character on
    # non-Windows hosts).
    root = root |> Platform.normalize_separators() |> Platform.trim_trailing_separators()
    expanded = abs_path |> Platform.safe_expand() |> Platform.normalize_separators()

    if EvoGit.Platform.path_under?(expanded, root) do
      relative =
        expanded
        |> Path.relative_to(root)
        |> then(fn
          "" -> "./"
          "." -> "./"
          p -> if String.starts_with?(p, "./"), do: p, else: "./" <> p
        end)

      {:ok, relative}
    else
      :not_in_repo
    end
  end

  @doc """
  Processes an individual subagent result into an indexed result tuple.

  Returns `{index, tool_call_id, tool_name, output}`.
  """
  @spec process_subagent_result(
          call :: map(),
          index :: non_neg_integer(),
          result :: term(),
          state :: State.t()
        ) :: {non_neg_integer(), String.t(), String.t(), String.t()}
  def process_subagent_result(call, index, result, _state) do
    output = format_subagent_result(result)
    name = ReqLLM.ToolCall.name(call)

    tool_call_id = call.id || name || "unknown"
    {index, tool_call_id, name, output}
  end

  @doc """
  Formats a subagent result for inclusion in the LLM context.
  """
  @spec format_subagent_result(term()) :: String.t()
  def format_subagent_result({:error, :path_ignored}) do
    "Error: Cannot spawn subagent in an ignored folder. The current working directory is ignored by git. Hint: the path must not be gitignored — if the folder is needed, ensure it is tracked by git (not listed in .gitignore)."
  end

  def format_subagent_result({:error, {:spatial_contract_violation, msg}}) do
    "Error: #{msg}"
  end

  def format_subagent_result({:error, {:workspace_member_out_of_scope, msg}}) do
    "Error: #{msg}"
  end

  def format_subagent_result({:error, :path_not_exist}) do
    """
    Error: The assigned node path does not exist in the repository.
    Please verify that the path is correct and is in the repository.
    Note: git does not track empty directories,
    - If the path is a directory, ensure that the path contains at least one tracked file (empty CONTEXT.md or .gitkeep is a common choice), you can use the `make_dir` tool to create a directory and auto create a tracked file within and commit it.
    - If the path is a file, ensure that the file is tracked by git. You can use the `create_files` tool to create the file and commit it.
    """
  end

  def format_subagent_result({:error, :max_depth_exceeded}) do
    "Error: Maximum subagent recursion depth reached. Hint: complete the work at the current level instead of spawning further subagents, or report back to the parent agent."
  end

  def format_subagent_result({:error, :recovery_failed}) do
    "Error: The subagent exceeded its execution limit (ran out of turns) and could not complete its task in time. " <>
      "Hint: the objective was likely too large or complex for a single subagent. Try breaking the work into smaller, more focused sub-tasks, " <>
      "or complete the work directly at the current level instead of delegating."
  end

  def format_subagent_result({:error, :agent_max_retries_exceeded}) do
    "Error: Subagent failed due to an infrastructure/runtime issue (repeated crashes). " <>
      "Hint: this may be a transient system error — retry the spawn once, and if it persists report the issue to the user. "
  end

  def format_subagent_result({:error, :unknown_error}) do
    "Error: An unexpected error occurred while running the subagent. Hint: please retry the spawn once, and if it persists report the issue to the user."
  end

  def format_subagent_result({:error, {:llm_request_rejected, message}}) do
    "Error: #{message} " <>
      "Hint: this non-retryable provider/request error will repeat on every retry — fix the model profile/request parameters or report the problem to the user instead of re-spawning this subagent."
  end

  def format_subagent_result({:error, reason}) do
    "Error: Subagent failed due to an unexpected error (#{inspect(reason)}). Please retry the spawn or report this issue to the user if it persists."
  end

  def format_subagent_result({:ok, %Result{result: result, commit_sha: commit_sha}}) do
    """
    # Result
    #{result}

    # Final Commit
    #{commit_sha}
    """
    |> String.trim()
  end

  def format_subagent_result(text) when is_binary(text), do: text
  def format_subagent_result(other), do: inspect(other)

  @doc false
  def accumulate_subagent_usages(results) do
    Enum.reduce(results, Usage.zero(), fn
      {:ok, %Result{usage: %Usage{} = usage}}, acc -> Usage.add(acc, usage)
      _, acc -> acc
    end)
  end

  # --- Private Helpers ---

  # Separates indexed subagent calls into valid (have a path) and invalid (missing path).
  # Invalid calls get immediate error results to feed back to the LLM.
  defp split_valid_subagent_calls(indexed_calls) when is_list(indexed_calls) do
    Enum.reduce(indexed_calls, {[], []}, fn {call, index} = indexed_call,
                                            {valid_acc, invalid_acc} ->
      name = ReqLLM.ToolCall.name(call)
      args = ReqLLM.ToolCall.args_map(call)
      raw_path = Map.get(args, "path")

      if is_nil(raw_path) or raw_path == "" do
        tool_call_id = call.id || name || "unknown"

        error_msg =
          "Error: Missing required 'path' argument for subagent tool '#{name}'. Please specify a relative or absolute path for the subagent to operate in."

        {valid_acc, [{index, tool_call_id, name, error_msg} | invalid_acc]}
      else
        {[indexed_call | valid_acc], invalid_acc}
      end
    end)
  end

  # Builds AgentSpecs for the valid calls and converts any path-resolution
  # errors into indexed error results for LLM feedback.
  # Returns `{specs_with_index, path_error_results}`, where `specs_with_index` is
  # `[{original_index, %AgentSpec{}}]` in tool-call order so specs, results and
  # calls stay aligned (path errors are split out and carry their own index).
  defp build_specs_and_errors(valid_calls, state) do
    spec_results = build_subagent_specs(valid_calls, state)

    # Separate valid AgentSpecs from path-resolution errors
    {subagent_specs, path_errors} =
      Enum.split_with(spec_results, &is_struct(&1, AgentSpec))

    # `build_subagent_specs/2` emits one entry per valid call, in order, so the
    # valid calls' indices zip 1:1 with the produced specs.
    specs_with_index =
      valid_calls
      |> Enum.map(fn {_call, index} -> index end)
      |> Enum.zip(subagent_specs)

    # Convert path-resolution errors to invalid result format for LLM feedback
    path_error_results =
      Enum.map(path_errors, fn {:error, {call, index, error_msg}} ->
        name = ReqLLM.ToolCall.name(call)
        tool_call_id = call.id || name || "unknown"
        {index, tool_call_id, name, "Error: #{error_msg}"}
      end)

    {specs_with_index, path_error_results}
  end

  # Converts a scheduler-level error (e.g. scheduler paused) from spawn_sub_agents
  # into per-subagent error results so the parent agent gets a clear message.
  defp scheduler_error_results(valid_calls, results, path_error_results, invalid_results) do
    error_results =
      Enum.map(valid_calls, fn {call, index} ->
        name = ReqLLM.ToolCall.name(call)
        tool_call_id = call.id || name || "unknown"
        {index, tool_call_id, name, format_subagent_result(results)}
      end)

    error_results ++ path_error_results ++ Enum.reverse(invalid_results)
  end

  # Separates subagent results into children mergeable into the parent and
  # details of results that committed to a DIFFERENT repository (nothing to merge
  # into the parent's worktree).
  # A child is mergeable when its repo id equals the PARENT's repo id.
  # Returns `{children, cross_repo_details}` with `children` in spawn order as
  # `ContextMerge.child()` maps.
  @doc false
  @spec collect_mergeable_results(
          [{non_neg_integer(), AgentSpec.t()}],
          [term()],
          String.t()
        ) :: {[ContextMerge.child()], [{String.t(), String.t()}]}
  def collect_mergeable_results(specs_with_index, results, parent_repo_id) do
    {children, cross_repo_details} =
      specs_with_index
      |> Enum.zip(results)
      |> Enum.reduce({[], []}, fn {{index, spec}, result}, {children, details} ->
        case result do
          {:ok, %Result{commit_sha: sha} = completed} when is_binary(sha) ->
            if spec.repo_id == parent_repo_id do
              child =
                merge_child(
                  index,
                  completed,
                  spec.context_node.path,
                  spec.agent_module,
                  spec.objective
                )

              {[child | children], details}
            else
              {children, [{spec.repo_id, sha} | details]}
            end

          # A PAUSED child NEVER reaches a parent batch: a task pause freezes the
          # whole tree, the parent's batch is parked and cleared, and every agent
          # reports to the task freeze instead. `{:paused, _}` therefore merges
          # nothing here (nor does an error or a nil-commit completion).
          _ ->
            {children, details}
        end
      end)

    {Enum.reverse(children), Enum.reverse(cross_repo_details)}
  end

  @doc false
  # Shapes ONE `%EvoGit.Agent.ContextMerge.child{}` from a completed subagent
  # result. THE single place the child map is built, shared by the spawn path
  # (`collect_mergeable_results/3`, where `node_path` comes from the spec's
  # context node) and the crash-resume re-attach path
  # (`EvoGit.Agent.Resume.Reattach`, which re-derives it best-effort from the
  # interrupted call).
  #
  # `node_path` may be `nil`: `EvoGit.Agent.ContextMerge` normalizes an absent
  # node to the root (`"./"`), the most permissive ownership, so an unknown node
  # can never drop a legitimate edit.
  @spec merge_child(
          non_neg_integer() | nil,
          Result.t(),
          String.t() | nil,
          module() | nil,
          String.t() | nil
        ) :: ContextMerge.child()
  def merge_child(index, %Result{} = result, node_path, agent_module, objective) do
    %{
      index: index,
      commit_sha: result.commit_sha,
      branch: result.branch,
      node_path: node_path,
      agent_module: agent_module,
      objective: objective
    }
  end

  # Builds the system note describing completed subagents that committed to a
  # repository OTHER than the parent's, or an empty string when there are none.
  # This is the never-merged fallback: a child spawned from the parent's own
  # repository always lands inside it.
  defp build_cross_repo_note([]), do: ""

  defp build_cross_repo_note(cross_repo_details) do
    details_str =
      cross_repo_details
      |> Enum.map(fn {repo_id, sha} -> "  - #{repo_id}: #{sha}" end)
      |> Enum.join("\n")

    "\nSystem Note: #{length(cross_repo_details)} subagent(s) committed to another repository and were NOT merged into this one:\n#{details_str}"
  end

  # Builds the note fed back to the LLM from the merge report.
  # Preserves the historical "nothing to report" behavior: no mergeable children
  # and no other-repository details → nil; other-repository activity only → that
  # note; a merge that left HEAD unchanged → nil.
  @doc false
  @spec build_merge_message(
          Report.t() | nil,
          [ContextMerge.child()],
          String.t(),
          [{String.t(), String.t()}]
        ) :: String.t() | nil
  def build_merge_message(nil, [], cross_repo_note, cross_repo_details)
      when cross_repo_details != [] do
    cross_repo_note
  end

  def build_merge_message(nil, [], _cross_repo_note, _cross_repo_details), do: nil

  def build_merge_message(%Report{status: :no_changes}, _children, _note, _details), do: nil

  def build_merge_message(%Report{} = report, _children, cross_repo_note, _cross_repo_details) do
    ContextMerge.format_note(report, cross_repo_note)
  end

  def build_merge_message(_report, _children, _cross_repo_note, _cross_repo_details), do: nil

  # Deletes the branches of children whose work is in HEAD (`:merged` /
  # `:auto_resolved` only). Conflicted / not-attempted children keep their
  # branches — the failure note already names them, so nothing is repeated here.
  # A FAILED merge (`:conflict` / `:error`) preserves every branch: the merge was
  # aborted, so nothing is lost and the parent can retry or merge manually.
  @doc false
  @spec delete_merged_branches(Report.t() | nil, String.t()) :: :ok
  def delete_merged_branches(nil, _repo_path), do: :ok

  def delete_merged_branches(%Report{status: status}, _repo_path)
      when status in [:conflict, :error],
      do: :ok

  def delete_merged_branches(%Report{entries: entries}, repo_path) do
    entries
    |> Enum.filter(fn entry -> Map.get(entry, :status) in [:merged, :auto_resolved] end)
    |> Enum.map(&Map.get(&1, :branch))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.each(fn branch -> Git.delete_branch(repo_path, branch) end)

    :ok
  end

  def delete_merged_branches(_report, _repo_path), do: :ok

  # Formats each subagent result into an indexed result tuple for the LLM context.
  defp build_indexed_results(valid_calls, results, state) do
    Enum.zip(valid_calls, results)
    |> Enum.map(fn {{call, index}, result} ->
      process_subagent_result(call, index, result, state)
    end)
  end

  @doc false
  @spec perform_merge(String.t(), [ContextMerge.child()], String.t()) :: Report.t() | nil
  def perform_merge(_repo_path, [], _parent_node_path), do: nil

  def perform_merge(repo_path, children, parent_node_path) do
    ContextMerge.merge_children(repo_path, children, parent_node_path: parent_node_path)
  end

  # Builds the PhyloGraphNode of a child born on the PARENT's own repository,
  # validating a user-supplied `commit_id` there.
  #
  # Returns `{:ok, PhyloGraphNode.t()}` on success, or `{:error, error_message}` when
  # a user-provided commit_id does not exist in the repository (early validation so the
  # LLM gets a clear, actionable error instead of a generic retry-exhausted crash).
  #
  defp build_subagent_phylo_node(commit_id, repo_path, parent) do
    # A relative-path child, or an absolute-path child pointing back into the
    # parent's own repository: base off the parent's worktree and its live
    # current commit.
    if commit_id do
      case Git.rev_parse(repo_path, commit_id) do
        {:ok, _sha} ->
          {:ok,
           %PhyloGraphNode{
             repo: repo_path,
             base_commit: commit_id,
             current_commit: commit_id
           }}

        {:error, {_code, msg}} ->
          {:error,
           "Error: The specified commit ID '#{commit_id}' does not exist in the repository. Please verify the commit SHA is correct and exists in the current repository's git history. Git error: #{msg}"}
      end
    else
      # The parent's LIVE commit comes from the OWNED `%State{}` it carries into
      # this spawn (`state`), never from the summary row.
      base = parent.current_commit

      {:ok,
       %PhyloGraphNode{
         repo: repo_path,
         base_commit: base,
         current_commit: base
       }}
    end
  end

  # Appends git's error detail (the `{code, msg}` / `{:enoent, msg}` shapes from
  # `Git.run/2`) when available; empty string otherwise.
  defp git_error_detail({code, msg}) when is_integer(code) and is_binary(msg),
    do: " Git error: #{code}: #{msg}"

  defp git_error_detail({:enoent, msg}) when is_binary(msg), do: " Git error: #{msg}"
  defp git_error_detail(_other), do: ""
end
