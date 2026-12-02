defmodule EvoGit.TaskRegistry.TaskExecutor do
  @moduledoc """
  Task execution functions for `EvoGit.TaskRegistry`.

  These functions run in spawned processes under `Task.Supervisor` — NOT in the
  GenServer process. They call into `EvoGit.Runtime.*` modules to perform the
  actual genesis, evolution, or skill extraction work.

  A task admitted on a VCT WORKSPACE point is a WORKSPACE RUN
  (`docs/workspace-model.md` §3): `:evolve` (and a custom evolve) runs the
  workspace runtime (the root agent works one level above every member
  repository) — ONE-SHOT by default, and INTERACTIVE when the task opts carry
  `session_mode: "interactive"`, which drives the session phase
  `EvoGit.Runtime.WorkspaceSession` with the same spec shape, worktrees,
  workspace directory and per-member report. `:genesis` and `:extract_skills`
  stay repository-scoped by running in the PRIMARY member. Both evolve branches
  share ONE context helper, so
  `:merge_from` / `:resume_from` seed a continued workspace task's per-member
  starting commits (`:workspace_bases`) exactly like an ordinary evolve task.
  """

  alias EvoGit.TaskRegistry.MergeContext
  alias EvoGit.TaskRegistry.ResumeContext
  alias EvoGit.TaskRegistry.RuntimeOpts

  @process_registry EvoGit.TaskRegistry.ProcessRegistry

  @doc """
  Execute a genesis, evolve, skill extraction, or reflect task.

  Runs in a separate process under `Task.Supervisor`.

  `server` is the registered name of the `EvoGit.TaskRegistry` instance that
  owns this task. It is stored in the process dictionary under
  `:evogit_task_registry_server` BEFORE any per-type work runs, so callbacks
  made from inside this process (e.g. `MergeContext`/`ResumeContext` loading the
  previous task) resolve back to the SAME registry instance via
  `EvoGit.TaskRegistry.server/0`. Defaults to `__MODULE__` (the production
  singleton), so `execute_task/3` is unchanged for every existing caller.
  """
  def execute_task(task_type, opts, task_id, server \\ __MODULE__) do
    Process.put(:evogit_task_registry_server, server)

    # TaskRegistry must admit before persistence. Recheck here so a profile
    # removed/changed after enqueue cannot silently select a default.
    with :ok <- admit_task_shape(task_type, opts),
         {:ok, opts} <- RuntimeOpts.admit_model_selection(opts, EvoGit.Config.resolve()) do
      ensure_task_tmpdir(task_id, opts)
      do_execute_task(task_type, opts, task_id)
    end
  end

  # A `:reflect` task is REPO-LESS by design: it has no repository or worktree,
  # so a workspace point (which names a multi-repository location) cannot be its
  # subject. Refuse it explicitly instead of silently dropping the workspace
  # facts and running the repo-less self-reflective agent as if nothing were
  # asked. Every other task type keeps today's behaviour.
  defp admit_task_shape(:reflect, opts) do
    if workspace_task?(opts), do: {:error, :workspace_not_supported_for_reflect}, else: :ok
  end

  defp admit_task_shape(_task_type, _opts), do: :ok

  # Creates the shared per-task scratch directory at the SINGLE catch-all choke
  # point (this public entry funnels every task type), AFTER the process-
  # dictionary seam is installed and BEFORE `do_execute_task/3`, so the dir
  # exists before any agent can spawn a tool regardless of task type.
  # `EvoGit.TaskTmpdir.ensure/2` is idempotent and NEVER raises (a filesystem
  # failure is logged and the path is still returned), so no try/rescue is
  # warranted. `opts[:path]` is the task's PRIMARY repo path — deliberately
  # `Keyword.get/3` so a nil/missing `:path` (repo-less/`:reflect` tasks) does
  # not crash the wrapper and correctly falls back to system mode.
  #
  # A WORKSPACE RUN (`vct:///workspaces/<slug>`) executes in the workspace's
  # materialized directory, which lies INSIDE the VCT root git repository, so
  # with `[tmp] mode = "per_repo"` the per-repo dir would be created as
  # `<workspace>/.genesis/tmp` — an untracked artifact inside the VCT tree.
  # Passing `nil` as the primary path makes `TaskTmpdir` fall back to its system
  # root.
  defp ensure_task_tmpdir(task_id, opts) do
    _ = EvoGit.TaskTmpdir.ensure(task_id, tmpdir_repo_path(opts))
    :ok
  end

  # The primary-repo path handed to `EvoGit.TaskTmpdir` (test seam). A workspace
  # run answers `nil` so `[tmp] mode = "per_repo"` resolves to the system root
  # instead of `<workspace>/.genesis/tmp`; every other task type keeps
  # `opts[:path]`.
  @doc false
  def tmpdir_repo_path(opts) when is_list(opts) do
    if workspace_task?(opts), do: nil, else: Keyword.get(opts, :path)
  end

  # The ONE repository a single-repository task (skill extraction) works on (test
  # seam). A workspace task answers its PRIMARY member's OS path, never the
  # workspace's materialized directory — that is a mirror dir inside the VCT root
  # repo, not a git repository — and raises `ArgumentError` when the workspace has
  # no usable primary. Every other task answers `opts[:path]` verbatim
  # (`Keyword.fetch!/2`, so a missing path still raises `KeyError`).
  @doc false
  def extract_skills_repo_path(opts) when is_list(opts) do
    if single_repo_workspace?(opts),
      do: workspace_primary_path!(opts),
      else: Keyword.fetch!(opts, :path)
  end

  # Genesis stays REPOSITORY-SCOPED even on a workspace point: it creates one
  # new codebase in ONE repository, so it runs in the workspace's PRIMARY member
  # exactly like an ordinary repo task (`docs/workspace-model.md` §3).
  defp do_execute_task(:genesis, opts, task_id) do
    register_task_process(task_id)

    {_input_arg, runtime_opts} =
      opts
      |> genesis_repo_opts!()
      |> RuntimeOpts.build_common_runtime_opts(task_id, :genesis)

    prompt = Keyword.get(opts, :prompt, "")
    EvoGit.Runtime.Genesis.run(prompt, runtime_opts)
  end

  defp do_execute_task(:evolve, opts, task_id) do
    if workspace_task?(opts) do
      do_execute_workspace(opts, task_id)
    else
      do_execute_evolve(opts, task_id)
    end
  end

  # Skill extraction is SINGLE-repository work: it reads one repository's history.
  # On a workspace task that repository is the PRIMARY member (`workspace_primary_path!/1`),
  # never the workspace's materialized directory — that is a mirror dir inside the
  # VCT root repo, not a git repository. No workspace fact is forwarded, so the
  # `EvoGit.Runtime.SkillExtraction` opts stay single-repo.
  defp do_execute_task(:extract_skills, opts, task_id) do
    register_task_process(task_id)
    repo_path = extract_skills_repo_path(opts)
    Application.ensure_all_started(:evo_git)

    runtime_opts =
      [repo_path: repo_path, task_id: task_id] ++
        Keyword.take(opts, [:model_spec, :model_id, :model_id_locked])

    # Pass through PR context keys to the runtime
    pr_context_keys = [
      :pr_title,
      :pr_objective,
      :pr_summary,
      :pr_commit_history,
      :base_sha,
      :commit_sha,
      :user_note
    ]

    runtime_opts =
      Enum.reduce(pr_context_keys, runtime_opts, fn key, acc ->
        case Keyword.get(opts, key) do
          nil -> acc
          value -> Keyword.put(acc, key, value)
        end
      end)

    EvoGit.Runtime.SkillExtraction.run(runtime_opts)
  end

  defp do_execute_task(:reflect, opts, task_id) do
    register_task_process(task_id)

    # CRITICAL: do NOT call RuntimeOpts.build_common_runtime_opts here — it does
    # `Keyword.fetch!(opts, :path)` which raises KeyError (reflect tasks are
    # repo-less and have no :path). opts carries :objective, optional :model_id,
    # optional :source_root, optional :task_id-ish keys from the dashboard /
    # start_task tool.
    #
    # `session_mode: "interactive"` (a REPO-LESS reflect task) runs the
    # session-driving Assistant phase instead of the one-shot SelfReflective
    # engine. Every other value — including the default `"oneshot"` — keeps the
    # exact one-shot call below, byte-identically.
    if interactive_session?(opts) do
      EvoGit.Runtime.Assistant.run(
        Keyword.get(opts, :objective, ""),
        opts ++ [task_id: task_id]
      )
    else
      EvoGit.Runtime.SelfReflective.run(opts ++ [task_id: task_id])
    end
  end

  # A WORKSPACE RUN is NON-pausable and NON-persistent: its root agent works one
  # level ABOVE every member repository with one worktree per member. It applies
  # the SAME evolve-context processing as an ordinary evolve task: `merge_from` /
  # `resume_from` seed the per-member starting commits through
  # `:workspace_bases` (a workspace run has no single `:starting_commit`; a
  # `resume_from` merely continues a previous task's members from the commits it
  # produced).
  #
  # The run is ONE-SHOT by default and INTERACTIVE when the task opts say so:
  # `session_mode: "interactive"` drives the session phase
  # (`EvoGit.Runtime.WorkspaceSession`), which dispatches the same kind of agent
  # — same spec facts, worktrees, per-agent workspace directory and per-member
  # report — but keeps it alive across exchanges instead of blocking on one run.
  # The selector reads the RAW task opts (`interactive_session?/1`), exactly like
  # the repo-less `:reflect` clause: `session_mode` is a STRING at the data plane.
  defp do_execute_workspace(opts, task_id) do
    register_task_process(task_id)
    {objective, runtime_opts} = build_evolve_context(opts, task_id)

    if interactive_session?(opts) do
      EvoGit.Runtime.WorkspaceSession.run(objective, runtime_opts)
    else
      EvoGit.Runtime.Workspace.run(objective, runtime_opts)
    end
  end

  # Rewrites a workspace run's opts into an ORDINARY single-repository genesis run
  # in the PRIMARY member (`docs/workspace-model.md` §3): `:path` becomes that
  # member's OS path (`workspace_primary_path!/1`, shared with `:extract_skills`)
  # and every workspace fact is dropped, so the builder produces exactly the
  # runtime opts an ordinary genesis task gets. `:persistent_state` is dropped
  # too: admission FORCES it `false` for a workspace run (there is no single
  # restorable repository run), but a genesis run on the primary member IS an
  # ordinary repo run, so it restores the normal default (`true`) and stays
  # pausable/persistent like any other repo task. Exposed `@doc false` as the
  # test seam for that rewrite.
  @doc false
  def genesis_repo_opts!(opts) when is_list(opts) do
    if single_repo_workspace?(opts) do
      opts
      |> Keyword.put(:path, workspace_primary_path!(opts))
      |> Keyword.drop([
        :workspace,
        "workspace",
        :workspace_point,
        "workspace_point",
        :vct_point,
        "vct_point",
        :persistent_state,
        "persistent_state"
      ])
    else
      opts
    end
  end

  # The OS path of a workspace's PRIMARY member: the ONE repository that stands in
  # for a workspace task whose work is single-repository (genesis, skill
  # extraction). Raising is correct here — the caller persisted a workspace whose
  # primary member has no path, which is a spec error, not a runtime condition.
  # `EvoGit.Core.Workspace.from_opts/1` and `primary/1` are TOTAL, so a garbage
  # workspace fact raises this ONE descriptive error instead of failing somewhere
  # further into the run.
  defp workspace_primary_path!(opts) do
    workspace =
      EvoGit.Core.Workspace.from_opts(EvoGit.TaskRegistry.WorkspaceFacts.workspace_opt(opts))

    case EvoGit.Core.Workspace.primary(workspace) do
      %EvoGit.Core.Workspace.Member{path: path} when is_binary(path) and path != "" ->
        path

      _no_usable_primary ->
        raise ArgumentError,
              "a task on a workspace needs a resolvable primary member with an " <>
                "OS path: #{EvoGit.Core.Workspace.describe(workspace)} has none"
    end
  end

  # A WORKSPACE RUN is the ONE predicate `EvoGit.Core.Workspace.run?/1` applied
  # to the `:workspace` task opt (either key spelling, via `WorkspaceFacts`): a
  # value that normalizes to an `%EvoGit.Core.Workspace{}` — so `:workspace =>
  # false`, `nil` and a pointless map are NOT runs, while a malformed present
  # value is a spec error (`single_repo_workspace?/1`).
  defp workspace_task?(opts) do
    EvoGit.TaskRegistry.WorkspaceFacts.workspace_run?(opts)
  end

  # The SINGLE-REPOSITORY view (genesis, skill extraction) of a task that names
  # a workspace: a workspace RUN resolves its primary member, and a PRESENT but
  # unreadable `:workspace` value (`WorkspaceFacts.malformed_workspace?/1`) is a
  # spec error that must fail through the same descriptive `ArgumentError`
  # instead of silently running in the workspace's mirror directory.
  defp single_repo_workspace?(opts) do
    workspace_task?(opts) or EvoGit.TaskRegistry.WorkspaceFacts.malformed_workspace?(opts)
  end

  # The ordinary evolve path, byte-identical to the pre-workspace body: the
  # context processing lives in `build_evolve_context/2`, shared with the
  # workspace branch so both seed a continued task the same way.
  defp do_execute_evolve(opts, task_id) do
    register_task_process(task_id)
    {objective, runtime_opts} = build_evolve_context(opts, task_id)

    EvoGit.Runtime.Evolution.run(objective, runtime_opts)
  end

  # The SHARED evolve-context processing of an `:evolve` task, ordinary or
  # workspace: apply `:merge_from` first (trimmed; its keys stripped; the merge
  # context block prepended to the objective), then `:resume_from` (the previous
  # task's context and starting-commit seeding), else build the plain runtime
  # opts. Returns `{objective, runtime_opts}` for whichever phase runs it —
  # `Runtime.Evolution`, `Runtime.Workspace` or `Runtime.WorkspaceSession`.
  defp build_evolve_context(opts, task_id) do
    opts = apply_merge_from(opts, task_id)

    resume_from = Keyword.get(opts, :resume_from)

    if is_binary(resume_from) and String.trim(resume_from) != "" do
      ResumeContext.apply_resume_context(opts, task_id, String.trim(resume_from))
    else
      objective = Keyword.get(opts, :objective, "")
      {_input_arg, runtime_opts} = RuntimeOpts.build_common_runtime_opts(opts, task_id, :evolve)
      {objective, runtime_opts}
    end
  end

  # `:merge_from` names the completed task whose merge conflict this run
  # resolves; a blank/non-binary value leaves the opts untouched. The trimmed
  # value is passed on without the merge keys ever leaking into the runtime
  # opts.
  defp apply_merge_from(opts, task_id) do
    case Keyword.get(opts, :merge_from) do
      merge_from when is_binary(merge_from) ->
        trimmed = String.trim(merge_from)

        if trimmed != "" do
          MergeContext.apply_merge_context(
            opts,
            task_id,
            trimmed,
            Keyword.get(opts, :merge_target)
          )
        else
          opts
        end

      _ ->
        opts
    end
  end

  # The interactive-session driver selector. `:session_mode` is a STRING at the
  # data plane, kept under the STRING key by `EvoGit.Store.Codec`, so the reader
  # (`RuntimeOpts.session_mode_opt/1`) accepts BOTH spellings — otherwise a
  # DECODED task row re-dispatched without re-admission would silently run
  # one-shot (for a workspace that means `Runtime.Workspace` instead of
  # `Runtime.WorkspaceSession`). Anything other than the canonical
  # `"interactive"` (absent / `"oneshot"` / a nil `:path` task) keeps the
  # one-shot path.
  @doc false
  def interactive_session?(opts) do
    RuntimeOpts.session_mode_opt(opts) == "interactive"
  end

  @doc """
  Registers the current process (the spawned task process) in the
  `EvoGit.TaskRegistry.ProcessRegistry` under the `task_id` key. The Registry
  automatically monitors the registered process and removes the entry when it
  dies, providing O(1) lookup of "is this task's process alive?" by `task_id`.
  """
  def register_task_process(task_id) do
    Registry.register(@process_registry, task_id, :task)
  end

  @doc """
  Generates a random 16-character hex task ID.
  """
  def generate_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end
