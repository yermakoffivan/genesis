defmodule EvoGit.Runtime.WorkspaceSession do
  @moduledoc """
  Interactive WORKSPACE phase: ONE long-lived agent session on a VCT workspace
  point, run as a WRITABLE multi-repository run (`docs/workspace-model.md` §3,
  "Interactive sessions").

  Where `EvoGit.Runtime.Workspace` is the one-shot workspace task, this phase is
  its interactive sibling: it admits the same workspace facts, dispatches the
  same kind of agent — one root agent working one directory ABOVE every member
  repository — and then keeps that agent alive across exchanges instead of
  blocking on a single run.

  ## Session lifecycle

  1. The workspace facts (`opts[:workspace]`, a `%EvoGit.Core.Workspace{}` or
     its STRING-keyed map) and the canonical point (`opts[:workspace_point]` or
     `opts[:vct_point]`) are required; either being absent is a spec error
     (`{:error, :workspace_missing}`) caught BEFORE any dispatch.
  2. The root agent — `EvoGit.Agents.Manager`, or the agents.toml custom agent
     selected by `opts[:agent]` — and the interactive spec come from the ONE
     builder, `EvoGit.AgentScheduler.SessionOpts.build/1`, with `:path` set to
     the workspace point (never re-resolved here: admission already produced the
     canonical point) and `session_mode: "interactive"` forced.
  3. `EvoGit.AgentScheduler.start_session/1` returns the agent id WITHOUT
     blocking; the id is the handle every later message and the close use
     (`send_session_message/3`, `close_session/1`).
  4. The phase awaits the session's CLOSE for the whole session lifetime
     (`await_close/2` with an explicit `:infinity`): an interactive session ends
     only when it is closed, gracefully cancelled or force killed —
     deliberately no idle timeout. The task wrapper's cancellation path is what
     ends a session whose caller went away.

  ## Where the worktrees come from

  This module creates no worktree and no view directory: the spec facts
  (`:workspace`, `:workspace_point`, `:vct_point`) reach the scheduler, and
  `EvoGit.Agent.Session.Setup` provisions that agent's ONE worktree per required
  member inside the member's own repository (on ONE shared branch) plus the
  private per-agent view directory the agent runs in
  (`EvoGit.Runtime.Workspace.View`). This module creates no worktree and reads
  no repository itself: the per-member base map comes from the ONE shared
  `EvoGit.Runtime.Workspace.member_bases/2` — seeded from
  `opts[:workspace_bases]` (the previous workspace task's per-member commits)
  when such a commit RESOLVES in that member repository, else each member
  repository's HEAD — and that same seed rides the session spec, so the member
  worktrees are created from exactly the commit the report names.

  ## The view directory is reclaimed

  When the session ends (a close, a cancel or a kill) the phase removes the
  task's whole `<data_dir>/workspace_views/<task_id>` tree
  (`EvoGit.Runtime.Workspace.View.remove_task/2`) — best effort, after the
  report and the per-member commits exist. A failed deletion is logged and never
  changes the outcome.

  ## The report

  A session that closes with a terminal `%EvoGit.Agent.Result{}` is reported
  EXACTLY ONCE: `notify_finalizing/1` (the same pre-finalization broadcast every
  other phase fires) followed by `EvoGit.Runtime.Workspace.complete/3`, i.e.
  `EvoGit.Runtime.Helpers.workspace_report/4`. Its shape is the one-shot
  workspace report: `repos: %{member_id => %{commit_sha, branch_name,
  base_sha}}` for EVERY member, top-level `commit_sha`/`branch_name` mirrored
  from the PRIMARY member, and `vct: %{point, commit_sha}` for the best-effort
  VCT-root context commit. A start failure or a session that ends without a
  result returns the error verbatim and performs NO finalization.

  ## Non-persistence

  A workspace run is NON-persistent: the spec opts carry
  `persistent_state: false`, so no `agent_state.sqlite` row is written and no
  durable resume exists. Sessions are in-memory only — a BEAM restart loses the
  session and the task fails. Workspace runs are non-pausable elsewhere, so this
  phase adds no pause/resume handling.
  """

  alias EvoGit.Agent.Result
  alias EvoGit.AgentScheduler
  alias EvoGit.AgentScheduler.SessionOpts
  alias EvoGit.Core.Workspace
  alias EvoGit.Runtime.Helpers
  alias EvoGit.Runtime.Workspace.View

  require Logger

  @typedoc """
  A workspace session's outcome: the workspace report map on a closed session,
  or a failure term (spec error, start failure, session error).
  """
  @type report :: %{
          optional(:commit_sha) => String.t() | nil,
          optional(:branch_name) => String.t() | nil,
          optional(:result) => term(),
          optional(:tag) => String.t() | nil,
          optional(:repos) => map(),
          optional(:vct) => map(),
          optional(:usage) => term(),
          optional(:agent_count) => non_neg_integer()
        }

  @doc """
  Runs an interactive workspace session. Two entry arities:

    * `run(opts)` — objective read from `opts[:objective]` (default "")
    * `run(objective, opts)` — objective positional

  Blocks until the session closes, then returns `{:ok, workspace_report}` or
  `{:error, reason}`.
  """
  @spec run(keyword()) :: {:ok, report()} | {:error, term()}
  def run(opts) when is_list(opts) do
    run(Keyword.get(opts, :objective, ""), opts)
  end

  @doc """
  Runs an interactive workspace session with an explicit objective.

  Required opts: `:workspace` (the workspace facts), `:workspace_point` or
  `:vct_point` (the canonical point the session runs on). Optional:
  `:task_id` (the pre-finalization broadcast and the deterministic branch-name
  fallback), `:node_path` (default `"./"`), model selection (`:model_spec` /
  `:model_id` / `:model_id_locked`), `:agent` and the other session opts the
  scheduler and `EvoGit.AgentScheduler.SessionOpts.build/1` accept.
  `:workspace_bases` (the previous workspace task's per-member starting
  commits) is consumed here for the base map AND forwarded into the writable
  workspace spec, so every member worktree is based on the commit the report
  names (it never reaches the task row).

  An explicit `session_mode: "oneshot"` is rejected (`ArgumentError`): that mode
  belongs to the one-shot `EvoGit.Runtime.Workspace` phase.
  """
  @spec run(String.t(), keyword()) :: {:ok, report()} | {:error, term()}
  def run(objective, opts) when is_binary(objective) and is_list(opts) do
    ensure_interactive!(opts)

    opts = Keyword.put_new(opts, :node_path, "./")
    task_id = Keyword.get(opts, :task_id)

    with %Workspace{} = workspace <- Workspace.from_opts(Keyword.get(opts, :workspace)),
         {:ok, point} <- workspace_point(opts) do
      Logger.info(
        "WorkspaceSession: Starting interactive session for objective: #{objective} " <>
          "(#{Workspace.describe(workspace)}, point: #{point}, task: #{inspect(task_id)})"
      )

      bases =
        EvoGit.Runtime.Workspace.member_bases(
          workspace,
          Keyword.get(opts, :workspace_bases)
        )

      # The session's outcome is reported/handled first; the run's private view
      # directories are reclaimed afterwards, success AND failure.
      result = dispatch(objective, opts, point, bases, task_id)
      View.remove_task(task_id)
      result
    else
      nil ->
        Logger.error(
          "WorkspaceSession: no workspace facts on the task opts (task: #{inspect(task_id)})"
        )

        {:error, :workspace_missing}

      {:error, :workspace_missing} ->
        Logger.error(
          "WorkspaceSession: no workspace point on the task opts (task: #{inspect(task_id)})"
        )

        {:error, :workspace_missing}
    end
  end

  # --- spec + dispatch ------------------------------------------------------

  defp dispatch(objective, opts, point, bases, task_id) do
    case SessionOpts.build(session_opts(objective, opts, point)) do
      {:ok, spec} ->
        case AgentScheduler.start_session(spec) do
          {:ok, agent_id} ->
            Logger.info(
              "WorkspaceSession: Session #{agent_id} started (task #{inspect(task_id)})"
            )

            finalize(agent_id, task_id, bases, opts)

          {:error, reason} = error ->
            Logger.error(
              "WorkspaceSession: failed to start an interactive session: #{inspect(reason)}"
            )

            error
        end

      {:error, reason} = error ->
        Logger.error("WorkspaceSession: invalid session spec: #{inspect(reason)}")
        error
    end
  end

  # The custom root agent (agents.toml `opts[:agent]`) or the workspace default,
  # then the ONE session builder's opts: the caller's opts (they already carry
  # the workspace facts the scheduler and prompt assembly read) with this
  # phase's own identity forced on top. `:repo_less` is deleted because a
  # workspace session is the exact opposite: a writable multi-repository run,
  # and `:workspace_bases` (the runtime-only per-member seed map) stays in the
  # opts so `EvoGit.AgentScheduler.SessionOpts.build/1` forwards it into the
  # writable workspace spec.
  defp session_opts(objective, opts, point) do
    {agent_module, agent_opts} = Helpers.resolve_root_agent(opts, EvoGit.Agents.Manager)

    agent_opts
    |> Keyword.merge(opts)
    |> Keyword.put(:agent_module, agent_module)
    |> Keyword.put(:path, point)
    |> Keyword.put(:objective, objective)
    |> Keyword.put(:session_mode, "interactive")
    |> Keyword.delete(:repo_less)
  end

  # The canonical point is authoritative from admission; this phase never
  # re-resolves it through the VCT.
  defp workspace_point(opts) do
    case Keyword.get(opts, :workspace_point) || Keyword.get(opts, :vct_point) do
      point when is_binary(point) and point != "" -> {:ok, point}
      _absent -> {:error, :workspace_missing}
    end
  end

  # --- guard + finalize -----------------------------------------------------

  # An explicit non-interactive mode belongs to the one-shot workspace phase;
  # anything else (absent, or "interactive") is this phase's own business.
  defp ensure_interactive!(opts) do
    case SessionOpts.fetch_session_mode(opts) do
      {:ok, :oneshot} ->
        raise ArgumentError,
              "EvoGit.Runtime.WorkspaceSession is the interactive workspace phase: " <>
                "session_mode \"oneshot\" belongs to EvoGit.Runtime.Workspace " <>
                "(pass session_mode: \"interactive\" or omit it)"

      _other ->
        :ok
    end
  end

  defp finalize(agent_id, task_id, bases, opts) do
    case AgentScheduler.await_close(agent_id, :infinity) do
      {:ok, %Result{} = result} ->
        # Same order as every other phase: the broadcast fires once, then the
        # finalization step runs once.
        Helpers.notify_finalizing(task_id)
        EvoGit.Runtime.Workspace.complete(result, bases, opts)

      {:ok, other} ->
        Logger.error(
          "WorkspaceSession: session #{agent_id} returned a non-result: #{inspect(other)}"
        )

        {:error, {:unexpected_session_result, other}}

      {:error, reason} = error ->
        Logger.error(
          "WorkspaceSession: session #{agent_id} ended without a result: #{inspect(reason)}"
        )

        error
    end
  end
end
