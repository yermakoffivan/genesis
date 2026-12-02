defmodule EvoGit.TaskRegistry.TaskExecutorWorkspaceTmpdirTest do
  @moduledoc """
  Pins the WORKSPACE exception in `EvoGit.TaskRegistry.TaskExecutor`'s per-task
  tmpdir selection AND the workspace routing that goes with it.

  A workspace run (`vct:///workspaces/<slug>`) executes in the workspace's own
  materialized directory, which lies INSIDE the VCT root git repository. In
  `[tmp] mode = "per_repo"` the per-repo managed root is
  `<primary repo>/.genesis/tmp`, so passing the workspace directory would create
  an untracked `.genesis` artifact inside the VCT tree. `TaskExecutor`'s
  `@doc false` seam `tmpdir_repo_path/1` therefore answers `nil` for a workspace
  task (→ the system root) and keeps `opts[:path]` byte-identically otherwise.

  The same file pins that `:evolve` on a workspace goes to
  `EvoGit.Runtime.Workspace` through the `:workspace_run_fun` seam (a 2-arity
  app-env function `run/2` consults before the scheduler), so the routing is
  proved without an LLM or a real agent.

  `async: false`: the `:workspace_run_fun` app-env seam is global. Everything
  else is process-local — the config dir is isolated per process
  (`EvoGit.TestSupport.ConfigDir.isolate!/1`) and the `:persistent_term` config
  snapshot is keyed by that unique path, and the `:system`-root write the
  workspace resolves to is reclaimed by `EvoGit.TaskTmpdir.reclaim/2` in
  `on_exit`.
  """

  use ExUnit.Case, async: false

  alias EvoGit.Config
  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.TaskExecutor
  alias EvoGit.TaskTmpdir
  alias EvoGit.TestSupport.ConfigDir

  setup do
    _ = ConfigDir.isolate!("evogit_workspace_tmpdir")
    File.mkdir_p!(Config.config_dir())
    File.write!(Config.config_path(), "[tmp]\nmode = \"per_repo\"\n")
    # Config reads come from the RAM snapshot; a direct write needs the reload.
    Config.Cache.reload()

    assert TaskTmpdir.mode() == :per_repo

    workspace_dir =
      Path.join(
        System.tmp_dir!(),
        "evogit_ws_tmp_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace_dir)
    on_exit(fn -> File.rm_rf(workspace_dir) end)

    %{workspace_dir: workspace_dir, facts: workspace_facts(workspace_dir)}
  end

  test "tmpdir_repo_path/1 answers nil for a workspace task in BOTH key spellings", %{
    workspace_dir: workspace_dir,
    facts: facts
  } do
    # Atom-keyed: the shape `RuntimeOpts.admit_task_path/1` builds.
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir, workspace: facts) == nil

    # String-keyed: the shape a DECODED persisted row hands back.
    assert TaskExecutor.tmpdir_repo_path([{:path, workspace_dir}, {"workspace", facts}]) == nil

    # A `nil` workspace fact and no workspace key at all keep the primary repo
    # path.
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir, workspace: nil) == workspace_dir
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir) == workspace_dir
    # A repo-less task has no `:path` at all — still nil, never a crash.
    assert TaskExecutor.tmpdir_repo_path([]) == nil
  end

  test "a workspace run's tmpdir is the system root and never <workspace>/.genesis", %{
    workspace_dir: workspace_dir,
    facts: facts
  } do
    task_id = "ws_tmp_#{System.unique_integer([:positive])}"
    opts = [path: workspace_dir, workspace: facts]
    on_exit(fn -> TaskTmpdir.reclaim(task_id, nil) end)

    dir = TaskTmpdir.ensure(task_id, TaskExecutor.tmpdir_repo_path(opts))
    root = TaskTmpdir.managed_root(nil)

    assert dir == Path.join(root, "task_#{task_id}")
    refute String.starts_with?(dir, workspace_dir)
    refute File.exists?(Path.join(workspace_dir, ".genesis"))
    # The workspace directory itself stays untouched.
    assert File.ls!(workspace_dir) == []
  end

  test "an ordinary task in the same per_repo mode still resolves under its repo", %{
    workspace_dir: workspace_dir
  } do
    task_id = "ordinary_tmp_#{System.unique_integer([:positive])}"

    path_for = TaskTmpdir.path_for(task_id, TaskExecutor.tmpdir_repo_path(path: workspace_dir))

    assert path_for == Path.join([workspace_dir, ".genesis", "tmp", "task_#{task_id}"])
  end

  test "an :evolve task on a workspace routes to Runtime.Workspace.run/2", %{
    workspace_dir: workspace_dir,
    facts: facts
  } do
    test_pid = self()

    with_run_seam(
      fn objective, runtime_opts ->
        send(test_pid, {:workspace_run, objective, runtime_opts})
        {:ok, %{result: "workspace seam"}}
      end,
      fn ->
        assert {:ok, %{result: "workspace seam"}} =
                 TaskExecutor.execute_task(
                   :evolve,
                   [path: workspace_dir, workspace: facts, objective: "do the workspace work"],
                   "ws-route-task"
                 )

        assert_received {:workspace_run, "do the workspace work", runtime_opts}
        assert runtime_opts[:repo_path] == workspace_dir
        assert runtime_opts[:workspace] == facts
        # A workspace run is never persistent: there is no single restorable
        # repository run behind it.
        assert runtime_opts[:persistent_state] == false
      end
    )
  end

  test "opts WITHOUT workspace facts never reach the workspace run seam", %{
    workspace_dir: workspace_dir
  } do
    test_pid = self()

    with_run_seam(
      fn objective, _runtime_opts ->
        send(test_pid, {:workspace_run, objective})
        {:ok, %{result: "unexpected"}}
      end,
      fn ->
        # An ordinary evolve run is routed by `TaskExecutor` to
        # `Runtime.Evolution`, never to the workspace runtime — and
        # `Runtime.Workspace.run/2` itself refuses a fact-less request before
        # touching the scheduler.
        assert {:error, :workspace_missing} =
                 EvoGit.Runtime.Workspace.run(
                   repo_path: workspace_dir,
                   objective: "not a workspace"
                 )

        refute_received {:workspace_run, _objective}
      end
    )
  end

  test "workspace: false, an empty map and the string false spelling are NOT workspace runs", %{
    workspace_dir: workspace_dir
  } do
    # A legitimate "not a workspace" marker never diverts the tmpdir: the
    # fallback is `opts[:path]`, not `nil`.
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir, workspace: false) == workspace_dir
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir, workspace: %{}) == workspace_dir

    assert TaskExecutor.tmpdir_repo_path([{:path, workspace_dir}, {"workspace", false}]) ==
             workspace_dir

    # The single-repository seam answers `opts[:path]` for each of those shapes,
    # proving it neither raises nor resolves a phantom workspace.
    assert TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: false) ==
             workspace_dir

    assert TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: %{}) ==
             workspace_dir

    assert TaskExecutor.extract_skills_repo_path([{:path, workspace_dir}, {"workspace", false}]) ==
             workspace_dir
  end

  test "a present but unreadable :workspace value is still a spec error", %{
    workspace_dir: workspace_dir
  } do
    # A string cannot name a workspace, so the single-repository resolvers fail
    # loudly instead of running in the workspace's mirror directory.
    message =
      assert_raise ArgumentError, fn ->
        TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: "garbage")
      end

    assert message.message =~ "workspace"
    assert message.message =~ "primary member"

    # A number is unreadable in exactly the same way.
    assert_raise ArgumentError, fn ->
      TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: 123)
    end

    assert_raise ArgumentError, fn ->
      TaskExecutor.genesis_repo_opts!(path: workspace_dir, workspace: "garbage")
    end

    # `tmpdir_repo_path/1` only CLASSIFIES runs, so an unreadable value is not a
    # raise there — it falls back to `opts[:path]` like any other non-run.
    assert TaskExecutor.tmpdir_repo_path(path: workspace_dir, workspace: "garbage") ==
             workspace_dir
  end

  test "interactive_session?/1 honours both spellings and the string spelling wins" do
    assert TaskExecutor.interactive_session?(session_mode: "interactive")
    assert TaskExecutor.interactive_session?([{"session_mode", "interactive"}])
    refute TaskExecutor.interactive_session?(session_mode: "oneshot")
    refute TaskExecutor.interactive_session?([])

    # `RuntimeOpts.session_mode_opt/1` prefers the STRING spelling, which is the
    # one `EvoGit.Store.Codec` keeps on a decoded task row.
    assert TaskExecutor.interactive_session?([
             {:session_mode, "oneshot"},
             {"session_mode", "interactive"}
           ])

    refute TaskExecutor.interactive_session?([
             {"session_mode", "oneshot"},
             {:session_mode, "interactive"}
           ])
  end

  # The minimal STRING-keyed workspace facts `admit_task_path/1` puts on a task
  # opt (`EvoGit.Core.Workspace.to_map/1`'s shape) — all `tmpdir_repo_path/1`
  # and the routing predicate need.
  defp workspace_facts(workspace_dir) do
    %Workspace{
      point: "vct:///workspaces/tmpdir",
      slug: "tmpdir",
      name: "Tmpdir",
      path: workspace_dir,
      members: [
        %Workspace.Member{
          id: "one",
          role: "primary",
          name: "one",
          path: Path.join(workspace_dir, "one")
        }
      ]
    }
    |> Workspace.to_map()
  end

  # Installs the app-env seam for the duration of `fun` (it is read at CALL time
  # by `Runtime.Workspace.run/2`), then restores the previous value.
  defp with_run_seam(seam, fun) do
    original = Application.get_env(:evo_git, :workspace_run_fun)
    Application.put_env(:evo_git, :workspace_run_fun, seam)

    try do
      fun.()
    after
      restore_run_seam(original)
    end
  end

  defp restore_run_seam(nil), do: Application.delete_env(:evo_git, :workspace_run_fun)

  defp restore_run_seam(value),
    do: Application.put_env(:evo_git, :workspace_run_fun, value)
end
