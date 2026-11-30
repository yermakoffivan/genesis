defmodule EvoDashWeb.ProjectsLive.OverviewTest do
  @moduledoc """
  Focused unit tests for the point-safe `EvoDashWeb.ProjectsLive.Overview.load/2`
  plus its pure point-model companions (`scope/1`, `member_options/1`,
  `workspace_slug/1`, `missing_refs/1`).

  The load contract: an OS path reads its git snapshot plus recent tasks as two
  independent `EvoDash.SafeCall.run/1` boundaries, while a VCT POINT (a
  workspace virtual node) resolves its physical directory INSIDE that same
  boundary purely to read recent tasks and reports NO git identity. A
  non-binary/blank path reads nothing.

  `load/2` runs in the CALLER process, so the `:node_context_vct_rpc` transport
  seam is installed with `Process.put/2` (never the BEAM-global app env) and a
  per-test-private VCT instance (`EvoDash.Test.IsolatedVCT`) provides the
  project registration `EvoDash.ProjectGit.snapshot/2` verifies against.

  `async: true` — every fixture is per-test-unique and the task row is written
  to the run-wide store with an exact-match `project_path` filter and deleted in
  `on_exit`.
  """

  use ExUnit.Case, async: true

  alias EvoDash.ProjectGit
  alias EvoDashWeb.ProjectsLive.Overview
  alias EvoGit.TaskInfo

  # Installs the transport seam for `EvoDash.NodeContext.physical_path/2`
  # (`Process.get(:node_context_vct_rpc)` first, then app env). `load/2` calls it
  # in THIS process, so the process dictionary reaches it; delete it afterwards
  # so it can never leak into another test on this process.
  setup do
    on_exit(fn -> Process.delete(:node_context_vct_rpc) end)
    :ok
  end

  describe "load/2 — VCT point (workspace virtual node)" do
    test "a workspace point reads tasks through its physical directory and reports no git identity" do
      # The `git: nil` assertion below is only meaningful if a git read on the
      # SAME directory WOULD have succeeded — so build a real repository and
      # register it as a project first (ProjectGit verifies the registration).
      EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_overview_test")

      dir = tmp_dir!()
      git_repo!(dir)
      unique = System.unique_integer([:positive])
      {:ok, link} = EvoGit.VCT.link(dir, name: "overview-load-#{unique}")
      assert link.path == dir

      # Discriminator first: a snapshot IS available for this directory, so the
      # point branch's nil git identity cannot be vacuous.
      assert {:ok, %{branch: _}} = ProjectGit.snapshot(node(), dir)

      point = "vct:///workspaces/overview-#{unique}"

      Process.put(:node_context_vct_rpc, fn _node, EvoGit.VCT, :physical_path, [^point] ->
        {:ok, {:ok, dir}}
      end)

      id = seed_task!(dir)

      # The point as a literal path matches no stored row — reading the task
      # proves the read resolved the POINT to its physical directory.
      assert %{git: git, tasks: tasks} = Overview.load(node(), point)
      assert is_nil(git)
      assert Enum.any?(tasks, &(&1.id == id))

      # The OS-path branch for the same directory is unchanged: a git snapshot
      # plus the same recent task. The two branches differ exactly by the point
      # handling.
      assert %{git: %{branch: _}, tasks: os_tasks} = Overview.load(node(), dir)
      assert Enum.any?(os_tasks, &(&1.id == id))
    end

    test "an unresolvable point yields an empty payload" do
      Process.put(:node_context_vct_rpc, fn _node, EvoGit.VCT, :physical_path, [_point] ->
        {:error, :vct_unavailable}
      end)

      assert %{git: nil, tasks: []} = Overview.load(node(), "vct:///workspaces/gone")
    end

    test "an inner point-resolution error also yields an empty payload" do
      Process.put(:node_context_vct_rpc, fn _node, EvoGit.VCT, :physical_path, [_point] ->
        {:ok, {:error, :not_found}}
      end)

      assert %{git: nil, tasks: []} = Overview.load(node(), "vct:///workspaces/unknown")
    end
  end

  describe "load/2 — non-binary or blank path" do
    test "reads nothing and never touches the physical-path transport" do
      Process.put(:node_context_vct_rpc, fn node, module, function, args ->
        send(self(), {:rpc, node, module, function, args})
        {:error, :should_not_be_called}
      end)

      assert %{git: nil, tasks: []} = Overview.load(node(), nil)
      assert %{git: nil, tasks: []} = Overview.load(node(), "")
      refute_received {:rpc, _, _, _}
    end
  end

  describe "point model companions" do
    test "scope/1 describes a workspace as a path-less virtual node" do
      point = "vct:///workspaces/my-slug"

      view = %{
        workspace: %{point: point, name: "W"},
        resolved: [%{point: "vct:///projects/a", path: "/a", name: "a"}],
        missing: [%{"point" => "vct:///projects/gone", "path" => nil}],
        nested: []
      }

      assigns = %{overview_workspace_point: point, workspaces: [view]}

      assert %{
               kind: :workspace,
               name: "W",
               path: nil,
               point: ^point,
               exec_path: ^point,
               virtual_node?: true
             } = Overview.scope(assigns)

      assert Overview.member_options(view) == [
               %{key: "vct:///projects/a", label: "a", path: "/a"}
             ]

      assert Overview.workspace_slug(point) == "my-slug"

      assert Overview.missing_refs(view) == ["vct:///projects/gone"]
    end
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp tmp_dir! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "overview-load-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)
    dir
  end

  # A REAL repository carrying one commit on `main`, so any git read of it
  # succeeds (the point branch's nil git identity must then be meaningful).
  defp git_repo!(dir) do
    {_, 0} = System.cmd("git", ["init", "--initial-branch=main", dir], stderr_to_stdout: true)

    File.write!(Path.join(dir, "seed.txt"), "seed\n")

    {_, 0} =
      System.cmd("git", ["add", "seed.txt"], cd: dir, stderr_to_stdout: true)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.email=test@example.com",
          "-c",
          "user.name=Test",
          "commit",
          "-m",
          "seed"
        ],
        cd: dir,
        stderr_to_stdout: true
      )

    File.rm_rf!(Path.join(dir, ".git/hooks"))
    dir
  end

  # Inserts ONE completed task whose stored project path is `dir`, under a
  # per-test-unique id, through the DIRECT run-wide store (never a TaskRegistry
  # cast, which would broadcast on "tasks"). Returns the id.
  defp seed_task!(dir) do
    id = "overview-load-task-#{System.unique_integer([:positive, :monotonic])}"

    task = %TaskInfo{
      id: id,
      type: :evolve,
      status: :completed,
      opts: [path: dir],
      started_at: DateTime.utc_now(),
      finished_at: DateTime.utc_now(),
      logs: [],
      result: nil
    }

    :ok = EvoGit.Store.put_task(EvoGit.Store, task)

    on_exit(fn ->
      # Teardown-only rescue: a cleanup failure must never mask a test failure.
      try do
        EvoGit.Store.delete_task(EvoGit.Store, id)
      rescue
        _ -> :ok
      end
    end)

    id
  end
end
