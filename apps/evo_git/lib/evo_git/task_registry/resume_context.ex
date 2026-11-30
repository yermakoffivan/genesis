defmodule EvoGit.TaskRegistry.ResumeContext do
  @moduledoc """
  Resume context builder for `EvoGit.TaskRegistry`.

  When an evolve task resumes from a previous task, this module builds the
  context block (commits, objective, result) that gets prepended to the new
  task's objective.

  A WORKSPACE run (a current task carrying `:workspace`) is seeded from the
  previous task's per-member `repos` map instead: `:workspace_bases` holds one
  starting commit per member the CURRENT workspace has and `:starting_commit`
  is never set (there is no single repository to seed). The retired
  `:foreign_repos` task opt is never read: a task row that still carries it
  behaves exactly like one that does not (`docs/workspace-model.md` §4).
  """

  alias EvoGit.TaskInfo
  alias EvoGit.TaskRegistry.PrevTaskRepos
  alias EvoGit.TaskRegistry.RuntimeOpts

  @doc """
  Builds the objective and `runtime_opts` for an evolve task that resumes from
  a previous task. Injects the previous task's context (commits, objective,
  result) into the new objective and sets `:starting_commit` to the previous
  task's end commit.

  A WORKSPACE run instead carries `:workspace_bases` (the previous task's
  per-member starting commits, restricted to the current workspace's members)
  on the returned `runtime_opts` and seeds no `:starting_commit` — the key
  rides `build_common_runtime_opts/3`'s whitelist slot (put only when the
  per-member map actually resolved a commit), so a plain run's opts stay
  byte-identical. Falls back gracefully if the previous task can't be found or
  has no useful data.
  """
  def apply_resume_context(opts, task_id, resume_from_id) do
    # Strip :resume_from so it never leaks into the runtime opts.
    opts_without_resume = Keyword.delete(opts, :resume_from)

    prev_task = EvoGit.TaskRegistry.get_task(resume_from_id)
    workspace = PrevTaskRepos.workspace_opt(opts_without_resume)

    opts_for_build =
      if is_nil(workspace),
        do: opts_without_resume,
        else: put_workspace_bases(opts_without_resume, prev_task, workspace)

    context_block = if prev_task, do: build_resume_context_block(prev_task), else: ""

    objective = Keyword.get(opts_for_build, :objective, "")
    objective = if context_block != "", do: context_block <> "\n\n" <> objective, else: objective
    opts_with_commit = maybe_put_starting_commit(opts_for_build, prev_task, workspace)

    {_input_arg, runtime_opts} =
      RuntimeOpts.build_common_runtime_opts(opts_with_commit, task_id, :evolve)

    {objective, runtime_opts}
  end

  # The workspace branch puts the per-member bases on the INPUT opts, so
  # `build_common_runtime_opts/3`'s `:workspace_bases` whitelist slot forwards
  # them (and omits the key when the map is empty).
  defp put_workspace_bases(opts, prev_task, workspace) do
    case PrevTaskRepos.workspace_bases(prev_task, workspace) do
      bases when map_size(bases) == 0 -> opts
      bases -> Keyword.put(opts, :workspace_bases, bases)
    end
  end

  # A workspace run owns one worktree per member: there is no single repository
  # whose end commit could seed `:starting_commit`, so the per-member bases are
  # the whole seeding and the key is never set.
  defp maybe_put_starting_commit(opts, _prev_task, workspace) when not is_nil(workspace), do: opts

  defp maybe_put_starting_commit(opts, %TaskInfo{commit_sha: sha}, _workspace)
       when is_binary(sha) and sha != "",
       do: Keyword.put(opts, :starting_commit, sha)

  defp maybe_put_starting_commit(opts, _prev_task, _workspace), do: opts

  @doc """
  Builds a "Previous Task Context" block string from a completed task's
  `%TaskInfo{}` struct. Includes commits, objective, and result summary.

  The block is fenced by `--- Previous Task Context ---` /
  `--- End Previous Task Context ---`. Sections are separated by blank
  lines; the objective and result sections wrap their (potentially
  multi-line) content in explicit `<<<BEGIN ...>>>` / `<<<END ...>>>`
  delimiters so the agent can never confuse a section label with its
  content, or the content with the outer fence. Returns an empty string
  if no useful context is available.
  """
  def build_resume_context_block(%TaskInfo{} = prev_task) do
    base_sha = prev_task.base_sha
    commit_sha = prev_task.commit_sha

    commits_line =
      cond do
        is_binary(base_sha) and base_sha != "" and is_binary(commit_sha) and commit_sha != "" ->
          "#{base_sha}..#{commit_sha}"

        is_binary(commit_sha) and commit_sha != "" ->
          commit_sha

        true ->
          nil
      end

    old_objective =
      case prev_task.opts do
        opts when is_list(opts) -> Keyword.get(opts, :objective) || Keyword.get(opts, :prompt)
        _ -> nil
      end

    agent_response = extract_result_summary(prev_task.result)

    commits_part = commits_line && "Previous task commits: #{commits_line}"

    objective_part =
      if is_binary(old_objective) and old_objective != "" do
        delimited_section("Previous task objective:", old_objective, "OBJECTIVE")
      end

    result_part =
      if is_binary(agent_response) and agent_response != "" do
        delimited_section("Previous task result:", agent_response, "RESULT")
      end

    parts = Enum.reject([commits_part, objective_part, result_part], &is_nil/1)

    if parts == [] do
      ""
    else
      "--- Previous Task Context ---\n" <>
        Enum.join(parts, "\n\n") <> "\n--- End Previous Task Context ---"
    end
  end

  def build_resume_context_block(_), do: ""

  # Wraps potentially multi-line section content in explicit BEGIN/END
  # delimiters: a label line, then the content between `<<<BEGIN MARKER>>>` /
  # `<<<END MARKER>>>`. The triple-angle-bracket, all-caps markers are chosen
  # so no plausible agent-generated text collides with them.
  defp delimited_section(label, content, marker) do
    "#{label}\n<<<BEGIN #{marker}>>>\n#{content}\n<<<END #{marker}>>>"
  end

  @doc """
  Extracts a human-readable summary string from a task result tuple
  (`{:ok, %{result: ...}}`, `{:error, reason}`, `{:exit, reason}`).
  """
  def extract_result_summary({:ok, %{result: summary}}) when is_binary(summary), do: summary

  def extract_result_summary({:ok, %{result: summary}}) when is_atom(summary),
    do: to_string(summary)

  def extract_result_summary({:error, reason}), do: "Error: #{inspect(reason)}"
  def extract_result_summary({:exit, reason}), do: "Exited: #{inspect(reason)}"
  def extract_result_summary(_), do: nil
end
