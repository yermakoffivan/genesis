defmodule EvoGit.TaskRegistry.MergeContext do
  @moduledoc """
  Merge-conflict-resolution context builder for `EvoGit.TaskRegistry`.

  When an evolve task is created to resolve a merge conflict for a completed
  task (`:merge_from`), this module loads the previous task and builds the
  context block (task id, shas, branch name, merge target, goal, hints) that
  gets prepended to the new task's objective. It also threads the previous
  task's end commit (`:starting_commit`) into the new task's opts.

  A WORKSPACE run (a current task carrying `:workspace`) is seeded from the
  previous task's per-member `repos` map instead: `:workspace_bases` holds one
  starting commit per member the CURRENT workspace has, and `:starting_commit`
  is never set (there is no single repository to seed). The retired
  `:foreign_repos` task opt is never read: a task row that still carries it
  behaves exactly like one that does not (`docs/workspace-model.md` §4).
  """

  alias EvoGit.TaskInfo
  alias EvoGit.TaskRegistry.PrevTaskRepos

  @doc """
  Builds the opts for an evolve task that resolves a merge conflict for the
  task identified by `merge_from`.

  Strips the `:merge_from`/`:merge_target` keys (they must never leak into the
  runtime opts), then — when the previous task is found — seeds the starting
  point and prepends the merge context block to the `:objective`.

  An ordinary task is seeded with `:starting_commit` (the previous task's end
  commit). A WORKSPACE run is seeded with `:workspace_bases` instead and never
  sets `:starting_commit`. Returns the original opts (minus the merge keys)
  when the previous task can't be found.
  """
  def apply_merge_context(opts, _task_id, merge_from, merge_target) do
    opts = Keyword.drop(opts, [:merge_from, :merge_target])
    prev_task = EvoGit.TaskRegistry.get_task(merge_from)

    if is_nil(prev_task) do
      opts
    else
      opts = seed(opts, prev_task)

      block = build_merge_context_block(prev_task, merge_target)

      objective = Keyword.get(opts, :objective, "")
      Keyword.put(opts, :objective, block <> "\n\n" <> objective)
    end
  end

  # A WORKSPACE run carries per-member bases: the previous task's per-member
  # `repos` map seeds each member's starting commit and no single-repository
  # `:starting_commit` is set.
  defp seed(opts, prev_task) do
    if PrevTaskRepos.workspace_opt(opts) do
      put_workspace_bases(opts, prev_task)
    else
      put_starting_commit(opts, prev_task)
    end
  end

  defp put_starting_commit(opts, %TaskInfo{commit_sha: sha}) when is_binary(sha) and sha != "",
    do: Keyword.put(opts, :starting_commit, sha)

  defp put_starting_commit(opts, _prev_task), do: opts

  defp put_workspace_bases(opts, prev_task) do
    case PrevTaskRepos.workspace_bases(prev_task, PrevTaskRepos.workspace_opt(opts)) do
      bases when map_size(bases) == 0 -> opts
      bases -> Keyword.put(opts, :workspace_bases, bases)
    end
  end

  @doc """
  Builds a "Merge Conflict Resolution Context" block string from a completed
  task's `%TaskInfo{}` struct and the merge target branch.
  """
  def build_merge_context_block(%TaskInfo{} = prev_task, merge_target) do
    base_sha = prev_task.base_sha
    commit_sha = prev_task.commit_sha
    branch_name = prev_task.branch_name || "unknown"
    target = merge_target || "unknown"

    base_line =
      if is_binary(base_sha) and base_sha != "" do
        ["Base sha: #{base_sha}"]
      else
        []
      end

    commit_line =
      if is_binary(commit_sha) and commit_sha != "" do
        ["End (commit) sha: #{commit_sha}"]
      else
        []
      end

    goal =
      "Goal: You are resolving a merge conflict for a completed task: merge the target " <>
        "branch into your worktree (`git merge #{target}`), resolve ALL conflicts by " <>
        "thoughtfully combining changes from both sides, commit the merged result, then " <>
        "continue developing on top of it until the integrated result is coherent " <>
        "(compiles/tests pass)."

    own_range =
      cond do
        is_binary(base_sha) and base_sha != "" and is_binary(commit_sha) and commit_sha != "" ->
          "#{base_sha}..#{commit_sha}"

        is_binary(commit_sha) and commit_sha != "" ->
          commit_sha

        true ->
          "<base>..<end sha>"
      end

    target_range =
      if is_binary(base_sha) and base_sha != "" do
        "#{base_sha}..#{target}"
      else
        "<base>..<target>"
      end

    hints = [
      "Hints:",
      "- Commit conflict resolutions before delegating follow-up work: agents and " <>
        "subagents always spawn at a clean checkout of a specific commit, so uncommitted " <>
        "changes in a worktree are invisible to subagents.",
      "- To understand the change, inspect `git log/diff #{own_range}` for the task's own " <>
        "changes and `git log/diff #{target_range}` for the changes made on the target " <>
        "side since the base.",
      "- If conflicts are hard to resolve in one pass, either do incremental milestone " <>
        "merges (merge earlier commits one at a time, resolving and committing each step), " <>
        "or resolve conflicts in a rough way first, commit, and then continue developing " <>
        "on top of that commit to integrate the missing pieces (subagent-friendly because " <>
        "the rough state is committed).",
      "- CONTEXT.md conflicts are ownership conflicts, not text conflicts: identify which " <>
        "side's node path OWNS the conflicting file (the node directory whose subtree " <>
        "contains it — the agent rooted at `./src` owns `./src/CONTEXT.md`, and the root " <>
        "agent at `./` is everybody's ancestor) and keep that side's version for that file.",
      "- When BOTH sides legitimately own the same node (a genuine same-node conflict, e.g. " <>
        "two agents both rooted at `./src`), do NOT pick one side wholesale: deliberately " <>
        "merge both sides — keep both sides' routing-table entries and both sets of " <>
        "documented facts, reconciling wording only where it is genuinely the same fact.",
      "- Prefer `edit_context` with small, surgical edits over rewriting whole CONTEXT.md " <>
        "files.",
      "- Never delete or drop another node's routing-table entries merely because they " <>
        "conflict textually: a routing entry for a child subdirectory must survive, and if " <>
        "both sides added different routing entries for different children, both belong in " <>
        "the merged table.",
      "- CONTEXT.md conflicts are never resolved by discarding one side's content; if " <>
        "ownership is genuinely ambiguous, keep both sides and note the ambiguity in the " <>
        "file."
    ]

    lines =
      [
        "--- Merge Conflict Resolution Context ---",
        "Previous task id: #{prev_task.id}"
      ] ++
        base_line ++
        commit_line ++
        ["Task branch name: #{branch_name}", "Merge target branch: #{target}", goal] ++
        hints ++
        ["--- End Merge Conflict Resolution Context ---"]

    Enum.join(lines, "\n")
  end

  def build_merge_context_block(_, _), do: ""
end
