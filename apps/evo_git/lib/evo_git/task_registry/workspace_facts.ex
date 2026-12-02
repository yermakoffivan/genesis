defmodule EvoGit.TaskRegistry.WorkspaceFacts do
  @moduledoc """
  The ONE task-opt funnel for a workspace run's facts.

  A task is a WORKSPACE RUN exactly when its `:workspace` task opt normalizes to
  an `%EvoGit.Core.Workspace{}`; `EvoGit.Core.Workspace.run?/1` is that ONE
  predicate, and every task-registry reader funnels through it here.
  `EvoGit.TaskRegistry.RuntimeOpts`, `EvoGit.TaskRegistry.Pause`,
  `EvoGit.TaskRegistry.PrevTaskRepos` and
  `EvoGit.TaskRegistry.TaskExecutor` no longer keep private copies — a private
  copy treated `:workspace => false` (or a pointless map) as a run.

  This module also owns the raw `:workspace` opt accessor (atom or string key)
  and the SHARED `:workspace_bases` seeding that
  `EvoGit.TaskRegistry.MergeContext` and `EvoGit.TaskRegistry.ResumeContext`
  both apply to a continued workspace task.
  """

  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.PrevTaskRepos

  @doc """
  The raw `:workspace` task opt under EITHER key spelling, or `nil` when absent.

  `:workspace` is written atom-keyed by `RuntimeOpts.admit_task_path/1` and
  atomized by `EvoGit.Store.Codec`, so a decoded row arrives atom-keyed; the
  string spelling is accepted defensively. The VALUE is returned UNVALIDATED —
  callers that need the run verdict use `workspace_run?/1` (the ONE predicate).
  """
  @spec workspace_opt(keyword() | term()) :: term()
  def workspace_opt(opts) when is_list(opts) do
    case Keyword.fetch(opts, :workspace) do
      {:ok, value} ->
        value

      :error ->
        case List.keyfind(opts, "workspace", 0) do
          {"workspace", value} -> value
          nil -> nil
        end
    end
  end

  def workspace_opt(_opts), do: nil

  @doc """
  `true` when the opts mark a WORKSPACE RUN — delegates to
  `EvoGit.Core.Workspace.run?/1` on the raw `:workspace` value.

  `:workspace => false`, `nil`, `%{}` and a map with no usable point all answer
  `false`; only a workspace map (or `%Workspace{}`) carrying a point answers
  `true`.
  """
  @spec workspace_run?(keyword() | term()) :: boolean()
  def workspace_run?(opts), do: Workspace.run?(workspace_opt(opts))

  @doc """
  `true` when the opts carry a PRESENT `:workspace` value the workspace model
  cannot read at all — a spec error, not a "no workspace" marker.

  The legitimate "not a workspace" markers are ABSENT, `nil`, a boolean and an
  empty map: `workspace_run?/1` answers `false` for each and the caller keeps its
  ordinary single-repository behaviour. Anything else — a string, a number, a
  list, a non-empty map with no usable point — names a workspace that cannot be
  resolved, so the single-repository resolvers (`TaskExecutor.extract_skills_repo_path/1`
  and `genesis_repo_opts!/1`) fail loudly instead of silently running in the
  workspace's mirror directory.
  """
  @spec malformed_workspace?(keyword() | term()) :: boolean()
  def malformed_workspace?(opts) do
    case workspace_opt(opts) do
      nil -> false
      value when is_boolean(value) -> false
      %Workspace{} -> false
      %{} = map -> map_size(map) > 0 and not Workspace.run?(map)
      _other -> true
    end
  end

  @doc """
  Puts the per-member `:workspace_bases` seed for a CONTINUED workspace task on
  `opts`, or returns `opts` unchanged.

  The seed is `EvoGit.TaskRegistry.PrevTaskRepos.workspace_bases/2` — the
  previous task's reported per-member commits intersected with the CURRENT
  workspace's member ids — put ONLY for a workspace run whose map resolved at
  least one commit. It is a RUNTIME-ONLY opt (`build_common_runtime_opts/3`
  forwards it; it is never persisted), shared by `MergeContext` and
  `ResumeContext` so both seed a continued task identically.
  """
  @spec put_workspace_bases(keyword(), EvoGit.TaskInfo.t() | nil) :: keyword()
  def put_workspace_bases(opts, prev_task) do
    if workspace_run?(opts) do
      case PrevTaskRepos.workspace_bases(prev_task, workspace_opt(opts)) do
        bases when map_size(bases) == 0 -> opts
        bases -> Keyword.put(opts, :workspace_bases, bases)
      end
    else
      opts
    end
  end
end
