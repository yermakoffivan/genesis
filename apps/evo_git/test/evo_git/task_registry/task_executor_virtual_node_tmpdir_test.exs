defmodule EvoGit.TaskRegistry.TaskExecutorVirtualNodeTmpdirTest do
  @moduledoc """
  Pins the VIRTUAL NODE exception in `EvoGit.TaskRegistry.TaskExecutor`'s
  per-task tmpdir selection.

  A virtual node is a `vct:///workspaces/<name>` task: it runs in its physical
  directory, which lies INSIDE the VCT root git repository and is READ-ONLY. In
  `[tmp] mode = "per_repo"` the per-repo managed root is
  `<primary repo>/.genesis/tmp`, so passing the node's physical directory would
  create an untracked `.genesis` artifact inside the node. `TaskExecutor`'s
  `@doc false` seam `tmpdir_repo_path/1` therefore answers `nil` for a virtual
  node (→ the system root) and keeps `opts[:path]` byte-identically otherwise.

  `async: true`: the whole assertion set runs in THIS process — the config dir
  is isolated per process (`EvoGit.TestSupport.ConfigDir.isolate!/1`) and the
  `:persistent_term` config snapshot is keyed by that unique path, so nothing
  app-global is mutated. The `:system`-root write the virtual node resolves to
  is reclaimed by `EvoGit.TaskTmpdir.reclaim/2` in `on_exit`.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Config
  alias EvoGit.TaskRegistry.TaskExecutor
  alias EvoGit.TaskTmpdir
  alias EvoGit.TestSupport.ConfigDir

  setup do
    _ = ConfigDir.isolate!("evogit_vnode_tmpdir")
    File.mkdir_p!(Config.config_dir())
    File.write!(Config.config_path(), "[tmp]\nmode = \"per_repo\"\n")
    # Config reads come from the RAM snapshot; a direct write needs the reload.
    Config.Cache.reload()

    assert TaskTmpdir.mode() == :per_repo

    physical =
      Path.join(
        System.tmp_dir!(),
        "evogit_vnode_physical_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(physical)
    on_exit(fn -> File.rm_rf(physical) end)

    {:ok, %{physical: physical}}
  end

  test "tmpdir_repo_path/1 answers nil for a virtual node in BOTH key spellings",
       %{physical: physical} do
    # Atom-keyed: the shape `RuntimeOpts.admit_task_path/1` builds.
    assert TaskExecutor.tmpdir_repo_path(path: physical, virtual_node: true) == nil
    # String-keyed: the shape a DECODED persisted row hands back.
    assert TaskExecutor.tmpdir_repo_path([{:path, physical}, {"virtual_node", true}]) == nil
    # A non-`true` marker and no marker at all keep the primary repo path.
    assert TaskExecutor.tmpdir_repo_path(path: physical, virtual_node: false) == physical
    assert TaskExecutor.tmpdir_repo_path(path: physical) == physical
    # A repo-less task has no `:path` at all — still nil, never a crash.
    assert TaskExecutor.tmpdir_repo_path([]) == nil
  end

  test "a virtual node's tmpdir is the system root and never <node>/.genesis",
       %{physical: physical} do
    task_id = "vnode_tmp_#{System.unique_integer([:positive])}"
    opts = [path: physical, virtual_node: true]
    on_exit(fn -> TaskTmpdir.reclaim(task_id, nil) end)

    dir = TaskTmpdir.ensure(task_id, TaskExecutor.tmpdir_repo_path(opts))
    root = TaskTmpdir.managed_root(nil)

    assert dir == Path.join(root, "task_#{task_id}")
    refute String.starts_with?(dir, physical)
    refute File.exists?(Path.join(physical, ".genesis"))
    # The node's physical directory itself stays untouched.
    assert File.ls!(physical) == []
  end

  test "an ordinary task in the same per_repo mode still resolves under its repo",
       %{physical: physical} do
    task_id = "ordinary_tmp_#{System.unique_integer([:positive])}"

    path_for = TaskTmpdir.path_for(task_id, TaskExecutor.tmpdir_repo_path(path: physical))

    assert path_for == Path.join([physical, ".genesis", "tmp", "task_#{task_id}"])
  end
end
