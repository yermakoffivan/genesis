defmodule EvoGit.AgentScheduler.WorkspaceMerge do
  @moduledoc """
  Per-MEMBER merge of a WORKSPACE parent's completed subagent commits.

  A writable WORKSPACE run (`docs/workspace-model.md` §3) owns ONE ordinary git
  worktree per member repository on one branch per agent, and its cwd is a VIEW
  directory of member symlinks — not a repository. Its children therefore commit
  into EACH MEMBER'S own repository, so the same-repo merge of
  `EvoGit.Agent.SubagentProcessing` (which runs git in the parent's cwd) can
  never collect them. This module is that missing step: for every member a child
  actually changed, the child's commit in that member is merged into the
  PARENT'S worktree of the SAME member — one repository at a time, so merging
  member A never touches member B.

  The merge itself is the ordinary ownership-aware engine
  (`EvoGit.Agent.ContextMerge.merge_children/3`): octopus first, per-child
  fallback, `CONTEXT.md` conflicts resolved by node ownership, and a genuine
  source conflict ABORTS the merge and leaves the parent's worktree clean at
  its own HEAD — the affected child/member is reported upward like any other
  merge failure, and no half-merged state is ever left behind.

  A member the child did not change (no committed member sha, or a member
  without a worktree in this run) is a NO-OP, so a single-member edit never
  provokes a merge in the other member repositories.

  Nothing here decides WHO may delegate: member scope is validated by
  `EvoGit.AgentScheduler.Subagents`. This module only collects what a completed
  batch produced.
  """

  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.ContextMerge
  alias EvoGit.Agent.ContextMerge.Report

  @typedoc """
  One completed subagent of a workspace batch: its spawn index and node path
  (for the ownership-aware `CONTEXT.md` resolution), its agent module/objective
  (for the note) and its PER-MEMBER commits (`member_id => commit_sha`).
  """
  @type child :: %{
          optional(:index) => non_neg_integer() | nil,
          optional(:node_path) => String.t() | nil,
          optional(:agent_module) => module() | nil,
          optional(:objective) => String.t() | nil,
          optional(:branch) => String.t() | nil,
          optional(:member_commits) => %{optional(String.t()) => String.t() | nil}
        }

  @typedoc """
  The outcome of merging ONE member: the merge engine's `%Report{}`, the member
  worktree's HEAD after the merge (`nil` unless the merge landed work) and the
  child branches deleted in that member's repository.
  """
  @type outcome :: %{
          report: Report.t(),
          head_sha: String.t() | nil,
          merged_branches: [String.t()]
        }

  @doc """
  Merges every child's PER-MEMBER commits into the parent's member worktrees.

  `member_worktrees` is the parent's `%{member_id => worktree_path}` map (its
  own checkouts, `EvoGit.AgentScheduler.WorktreeManager`'s tracked set) and
  `children` are the completed children in spawn order, each carrying its
  `:member_commits` map.

  Returns `%{member_id => outcome}` for every member where at least one child
  brought a commit. `opts[:parent_node_path]` is the parent's
  WORKSPACE-RELATIVE node path (`"./"` by default); it is re-based onto the
  member being merged so the ownership comparison sees member-relative paths.

  TOTAL: a non-map `member_worktrees`, no changed child or a member without a
  usable worktree all answer (an empty map / nothing for that member), and no
  git command ever runs outside a member's own worktree.
  """
  @spec merge_children(map(), [child()], keyword()) :: %{optional(String.t()) => outcome()}
  def merge_children(member_worktrees, children, opts \\ [])

  def merge_children(member_worktrees, children, opts)
      when is_map(member_worktrees) and is_list(children) and is_list(opts) do
    parent_node_path = Keyword.get(opts, :parent_node_path) || "./"

    member_worktrees
    |> member_ids_with_changes(children)
    |> Enum.reduce(%{}, fn member_id, acc ->
      worktree = Map.get(member_worktrees, member_id)

      case member_children(children, member_id) do
        [] ->
          acc

        member_children ->
          merge_member(acc, member_id, worktree, member_children, parent_node_path)
      end
    end)
  end

  def merge_children(_member_worktrees, _children, _opts), do: %{}

  @doc """
  Records the merged per-member HEADs on the CALLING (parent) agent process, in
  the `:workspace_member_commits` slot the completion step reads
  (`member_id => commit_sha`) — merged WITH whatever is already there, so an
  earlier member commit of the parent's own work is never dropped.

  Answers the map it contributed (empty when nothing merged).
  """
  @spec record_member_commits(%{optional(String.t()) => outcome()} | term()) ::
          %{optional(String.t()) => String.t()}
  def record_member_commits(outcomes) when is_map(outcomes) do
    heads =
      for {member_id, %{head_sha: sha}} <- outcomes,
          is_binary(sha) and sha != "",
          into: %{},
          do: {member_id, sha}

    if map_size(heads) > 0 do
      Process.put(:workspace_member_commits, Map.merge(existing_member_commits(), heads))
    end

    heads
  end

  def record_member_commits(_outcomes), do: %{}

  @doc """
  A human-readable note for the LLM describing what was merged per member, or
  `nil` when nothing changed (no member merged work and nothing conflicted).

  `outcomes` per member are the merge engine's OWN notes
  (`EvoGit.Agent.ContextMerge.format_note/2`), prefixed with the member they
  belong to, so a conflict names the member and the child it came from.
  """
  @spec format_note(%{optional(String.t()) => outcome()} | term()) :: String.t() | nil
  def format_note(outcomes) when is_map(outcomes) do
    lines =
      outcomes
      |> Enum.sort_by(fn {member_id, _outcome} -> member_id end)
      |> Enum.map(&member_note/1)
      |> Enum.reject(&is_nil/1)

    case lines do
      [] ->
        nil

      lines ->
        "System Note: subagent work was merged PER MEMBER of your workspace.\n" <>
          Enum.join(lines, "\n")
    end
  end

  def format_note(_outcomes), do: nil

  # --- Per-member merge ---

  defp merge_member(acc, member_id, worktree, member_children, parent_node_path) do
    if usable_worktree?(worktree) do
      report =
        ContextMerge.merge_children(worktree, member_children,
          parent_node_path: member_parent_node_path(parent_node_path, member_id)
        )

      Map.put(acc, member_id, %{
        report: report,
        head_sha: merged_head_sha(worktree, report),
        merged_branches: delete_merged_branches(worktree, report)
      })
    else
      Logger.warning(
        "AgentScheduler: workspace subagent work for member '#{member_id}' was not merged — " <>
          "this run tracks no worktree for that member"
      )

      acc
    end
  end

  # The member ids at least one child committed in, restricted to the members
  # THIS run tracks a worktree for, in a deterministic (sorted) order.
  defp member_ids_with_changes(member_worktrees, children) do
    children
    |> Enum.flat_map(&changed_member_ids/1)
    |> Enum.uniq()
    |> Enum.filter(&Map.has_key?(member_worktrees, &1))
    |> Enum.sort()
  end

  defp changed_member_ids(%{} = child) do
    case Map.get(child, :member_commits) do
      %{} = commits ->
        for {member_id, sha} <- commits, is_binary(sha) and sha != "", do: to_string(member_id)

      _absent ->
        []
    end
  end

  defp changed_member_ids(_child), do: []

  # The children (in spawn order) that committed in ONE member, re-based onto
  # that member's own commit sha — the shape `ContextMerge.merge_children/3`
  # merges.
  defp member_children(children, member_id) do
    Enum.flat_map(children, fn child ->
      case member_commit(child, member_id) do
        sha when is_binary(sha) and sha != "" ->
          [
            %{
              index: Map.get(child, :index),
              commit_sha: sha,
              branch: Map.get(child, :branch),
              node_path: Map.get(child, :node_path) || "./",
              agent_module: Map.get(child, :agent_module),
              agent_type: Map.get(child, :agent_type),
              objective: Map.get(child, :objective)
            }
          ]

        _absent ->
          []
      end
    end)
  end

  defp member_commit(%{} = child, member_id) do
    case Map.get(child, :member_commits) do
      %{} = commits -> Map.get(commits, member_id) || Map.get(commits, to_string(member_id))
      _absent -> nil
    end
  end

  defp member_commit(_child, _member_id), do: nil

  # The parent's node path RE-BASED onto one member: `"./alpha/src"` becomes
  # `"./src"` while merging member `alpha`, and the workspace root (`"./"`)
  # stays `"./"` — the parent of every member. Anything else (a path naming no
  # member of the merge) is the permissive workspace root.
  defp member_parent_node_path(parent_node_path, member_id) do
    case node_segments(parent_node_path) do
      [^member_id | rest] -> join_segments(rest)
      _segments -> "./"
    end
  end

  defp node_segments(node_path) when is_binary(node_path) do
    node_path
    |> String.replace("\\", "/")
    |> String.split("/", trim: true)
    |> Enum.reject(&(&1 in [".", ""]))
  end

  defp node_segments(_node_path), do: []

  defp join_segments([]), do: "./"
  defp join_segments(segments), do: "./" <> Enum.join(segments, "/")

  # The merged worktree's HEAD, recorded ONLY when the merge actually landed
  # work: a conflict/error is aborted by the engine (HEAD unchanged) and a
  # `:no_changes` report means the child's commit was already contained.
  defp merged_head_sha(worktree, %Report{status: :clean}) do
    case Git.rev_parse(worktree) do
      {:ok, sha} -> sha
      {:error, _reason} -> nil
    end
  end

  defp merged_head_sha(_worktree, _report), do: nil

  # Deletes the branches of the children whose work LANDED in this member
  # (`:merged` / `:auto_resolved` entries of a successful merge only). A
  # conflicted or failed merge keeps every branch: the note names it, and the
  # child's work stays recoverable in that member's repository.
  defp delete_merged_branches(worktree, %Report{status: :clean, entries: entries})
       when is_list(entries) do
    branches =
      entries
      |> Enum.filter(&(Map.get(&1, :status) in [:merged, :auto_resolved]))
      |> Enum.map(&Map.get(&1, :branch))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    Enum.each(branches, &Git.delete_branch(worktree, &1))
    branches
  end

  defp delete_merged_branches(_worktree, _report), do: []

  defp usable_worktree?(path), do: is_binary(path) and path != ""

  defp existing_member_commits do
    case Process.get(:workspace_member_commits) do
      %{} = commits -> commits
      _absent -> %{}
    end
  end

  defp member_note({member_id, %{report: report}}) do
    case ContextMerge.format_note(report, "") do
      nil -> nil
      text -> "Member '#{member_id}':\n" <> text
    end
  end

  defp member_note(_outcome), do: nil
end
