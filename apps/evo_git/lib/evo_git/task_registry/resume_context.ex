defmodule EvoGit.TaskRegistry.ResumeContext do
  @moduledoc """
  Resume context builder for `EvoGit.TaskRegistry`.

  When an evolve task resumes from a previous task, this module builds the
  context block (commits, objective, result, writable foreign repos) that gets
  prepended to the new task's objective. Caller-supplied `:foreign_repos` are
  normalized back into `%ForeignRepo{}` structs (persisted/task-opt entries may be
  string-keyed maps from a Codec JSON round trip) and each repo's `base_sha`
  is overridden with the previous task's result `repos` commit when present —
  per-repo starting commits, same as the merge-conflict flow.

  A WORKSPACE run (a current task carrying `:workspace`) is seeded from the
  previous task's per-member `repos` map instead: `:workspace_bases` holds one
  starting commit per member the CURRENT workspace has, `:starting_commit` is
  never set (there is no single repository to seed) and `:foreign_repos` — both
  the caller's and the previous task's — is never read or carried. Its context
  block therefore has no "Writable foreign repos:" line. A legacy task keeps the
  existing behaviour byte-identically.
  """

  alias EvoGit.Core.ForeignRepo
  alias EvoGit.TaskInfo
  alias EvoGit.TaskRegistry.PrevTaskRepos
  alias EvoGit.TaskRegistry.RuntimeOpts

  @doc """
  Builds the objective and `runtime_opts` for an evolve task that resumes from
  a previous task. Injects the previous task's context (commits, objective,
  result) into the new objective and sets `:starting_commit` to the previous
  task's end commit. Caller-supplied `:foreign_repos` flow through normalized
  to `%ForeignRepo{}` structs, with per-repo `base_sha` overridden from the
  previous task's result `repos` when present.

  A WORKSPACE run instead carries `:workspace_bases` (the previous task's
  per-member starting commits, restricted to the current workspace's members)
  on the returned `runtime_opts`, seeds no `:starting_commit` and drops
  `:foreign_repos` entirely — `build_common_runtime_opts/3` has no whitelist
  slot for the key, so it is put on the BUILT opts afterwards. Falls back
  gracefully if the previous task can't be found or has no useful data.
  """
  def apply_resume_context(opts, task_id, resume_from_id) do
    # Strip :resume_from so it never leaks into the runtime opts.
    opts_without_resume = Keyword.delete(opts, :resume_from)

    prev_task = EvoGit.TaskRegistry.get_task(resume_from_id)
    workspace = PrevTaskRepos.workspace_opt(opts_without_resume)

    {opts_for_build, context_block} =
      if is_nil(workspace) do
        opts = normalize_caller_foreign_repos(opts_without_resume, prev_task)
        {opts, if(prev_task, do: build_resume_context_block(prev_task), else: "")}
      else
        opts =
          opts_without_resume
          |> Keyword.delete(:foreign_repos)
          |> put_workspace_bases(prev_task, workspace)

        {opts, workspace_context_block(prev_task)}
      end

    objective = Keyword.get(opts_for_build, :objective, "")
    objective = if context_block != "", do: context_block <> "\n\n" <> objective, else: objective
    opts_with_commit = maybe_put_starting_commit(opts_for_build, prev_task, workspace)

    {_input_arg, runtime_opts} =
      RuntimeOpts.build_common_runtime_opts(opts_with_commit, task_id, :evolve)

    {objective, put_workspace_bases_runtime(runtime_opts, opts_for_build)}
  end

  # Normalize the caller-supplied :foreign_repos (entries may be string-keyed
  # maps from a Codec JSON round trip) and override each repo's base_sha with
  # the previous task's result repos commit when present. The key is only
  # (re)added when the normalized list is non-empty — a caller with no repos
  # keeps no :foreign_repos key.
  defp normalize_caller_foreign_repos(opts, prev_task) do
    case Keyword.get(opts, :foreign_repos) do
      foreign_repos when is_list(foreign_repos) ->
        repos =
          foreign_repos
          |> PrevTaskRepos.normalize_foreign_repos()
          |> PrevTaskRepos.apply_starting_commits(prev_task)

        case repos do
          [] -> opts
          repos -> Keyword.put(opts, :foreign_repos, repos)
        end

      _ ->
        opts
    end
  end

  defp put_workspace_bases(opts, prev_task, workspace) do
    case PrevTaskRepos.workspace_bases(prev_task, workspace) do
      bases when map_size(bases) == 0 -> opts
      bases -> Keyword.put(opts, :workspace_bases, bases)
    end
  end

  # `:workspace_bases` has no whitelist slot in `build_common_runtime_opts/3`,
  # so it is put on the BUILT runtime opts — and only when the per-member map
  # actually resolved something, leaving a plain run's opts byte-identical.
  defp put_workspace_bases_runtime(runtime_opts, opts_for_build) do
    case Keyword.get(opts_for_build, :workspace_bases) do
      bases when is_map(bases) and map_size(bases) > 0 ->
        Keyword.put(runtime_opts, :workspace_bases, bases)

      _ ->
        runtime_opts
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
  `%TaskInfo{}` struct. Includes commits, writable foreign repos, objective,
  and result summary.

  The block is fenced by `--- Previous Task Context ---` /
  `--- End Previous Task Context ---`. Sections are separated by blank
  lines; the objective and result sections wrap their (potentially
  multi-line) content in explicit `<<<BEGIN ...>>>` / `<<<END ...>>>`
  delimiters so the agent can never confuse a section label with its
  content, or the content with the outer fence. Returns an empty string
  if no useful context is available.
  """
  def build_resume_context_block(%TaskInfo{} = prev_task),
    do: do_build_resume_context_block(prev_task, true)

  def build_resume_context_block(_), do: ""

  # The resume block for a WORKSPACE run: identical, minus the "Writable foreign
  # repos:" line — a workspace run has no foreign repos, only members.
  defp workspace_context_block(%TaskInfo{} = prev_task),
    do: do_build_resume_context_block(prev_task, false)

  defp workspace_context_block(_), do: ""

  defp do_build_resume_context_block(%TaskInfo{} = prev_task, include_writable_repos?) do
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

    writable_repos_part =
      if include_writable_repos? do
        case prev_task.opts do
          opts when is_list(opts) ->
            case Keyword.get(opts, :foreign_repos) do
              repos when is_list(repos) ->
                repos
                |> Enum.map(&ForeignRepo.normalize/1)
                |> Enum.reject(&is_nil/1)
                |> PrevTaskRepos.writable_repos_line()

              _ ->
                nil
            end

          _ ->
            nil
        end
      end

    objective_part =
      if is_binary(old_objective) and old_objective != "" do
        delimited_section("Previous task objective:", old_objective, "OBJECTIVE")
      end

    result_part =
      if is_binary(agent_response) and agent_response != "" do
        delimited_section("Previous task result:", agent_response, "RESULT")
      end

    parts =
      Enum.reject([commits_part, writable_repos_part, objective_part, result_part], &is_nil/1)

    if parts == [] do
      ""
    else
      "--- Previous Task Context ---\n" <>
        Enum.join(parts, "\n\n") <> "\n--- End Previous Task Context ---"
    end
  end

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
