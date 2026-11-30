defmodule EvoGit.AgentScheduler.VirtualNodeDispatchTest do
  @moduledoc """
  Pins the WAVE-1 EXECUTION seams of a VCT VIRTUAL NODE in `agent_scheduler`:

    * `%EvoGit.AgentSpec{virtual_node}` — set from `opts[:virtual_node]`
      (default `false`);
    * `EvoGit.AgentScheduler.SpawnFacts.build_dispatch_ctx/6` — a virtual spec
      appends `virtual_node: true` + `vct_point`, with the node's physical
      directory as `repo_root` and the SYNTHETIC worktree path;
    * `EvoGit.AgentScheduler.Dispatch.resume_plan/5` — short-circuits to the
      plain first-attempt plan (no durable restore, no git call, no base).

  No scheduler, no ETS and no git repo is needed: every function here is pure
  over the spec/meta/plan it is handed.
  """

  use ExUnit.Case, async: true

  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.SpawnFacts
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode

  defmodule DummyAgent do
    use EvoGit.Agent

    def available_tools, do: []
  end

  @physical_dir "/home/user/vct-workspaces/demo"

  defp virtual_spec(extra_opts \\ []) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: @physical_dir},
      nil,
      DummyAgent,
      "virtual node objective",
      [virtual_node: true, vct_point: "vct:///workspaces/demo"] ++ extra_opts
    )
  end

  defp meta(spec, extra \\ []) do
    %SchedMeta{
      id: Keyword.get(extra, :id, 8_100_001),
      depth: 0,
      spec: spec,
      retries: Keyword.get(extra, :retries, 0),
      task_number: 7,
      task_id: "virtual-node-task"
    }
  end

  describe "EvoGit.AgentSpec virtual_node flag" do
    test "defaults to false and is set from opts" do
      plain =
        AgentSpec.new(
          %ContextNode{path: "./", repo: "/tmp/repo"},
          nil,
          DummyAgent,
          "x",
          []
        )

      assert plain.virtual_node == false
      assert virtual_spec().virtual_node == true
      assert virtual_spec().opts[:virtual_node] == true
    end
  end

  describe "SpawnFacts.build_dispatch_ctx/6 for a virtual node" do
    test "appends virtual_node: true and the vct_point on top of the ordinary ctx" do
      spec = virtual_spec()
      meta = meta(spec)
      plan = Dispatch.resume_plan(meta.id, spec, meta, @physical_dir, 0)

      ctx =
        SpawnFacts.build_dispatch_ctx(
          meta.id,
          meta,
          %{task_local_id: 3},
          plan,
          @physical_dir,
          "/synthetic/vct/.genesis/virtual/worker_T7_A3"
        )

      assert Keyword.get(ctx, :virtual_node) == true
      assert Keyword.get(ctx, :vct_point) == "vct:///workspaces/demo"
      # The node's physical directory is the repo root; the worktree path is the
      # synthetic one and is never materialized.
      assert Keyword.get(ctx, :repo_root) == @physical_dir

      assert Keyword.get(ctx, :worktree_path) ==
               "/synthetic/vct/.genesis/virtual/worker_T7_A3"

      # A virtual node is not repo-less: the repo-less ctx keys stay absent.
      refute Keyword.has_key?(ctx, :repo_less)
      refute Keyword.has_key?(ctx, :repo_less_repo_path)
      # No temporal anchor: no base commit.
      assert Keyword.get(ctx, :base_commit) == nil
    end

    test "a CHILD spec carrying opts[:virtual_node] gets the same ctx keys" do
      # The child spec is built elsewhere (`agent/subagent_processing.ex`); here
      # we pin that a spec carrying only the flag is treated identically.
      child =
        AgentSpec.new(
          %ContextNode{path: "./", repo: @physical_dir},
          nil,
          DummyAgent,
          "child objective",
          virtual_node: true
        )

      meta = meta(child)
      plan = Dispatch.resume_plan(meta.id, child, meta, @physical_dir, 0)

      ctx =
        SpawnFacts.build_dispatch_ctx(
          meta.id,
          meta,
          %{task_local_id: 4},
          plan,
          @physical_dir,
          "/synthetic/vct/.genesis/virtual/worker_T7_A4"
        )

      assert Keyword.get(ctx, :virtual_node) == true
      # `vct_point` is present with its (nil) value for a child without one.
      assert Keyword.has_key?(ctx, :vct_point)
      assert Keyword.get(ctx, :vct_point) == nil
      assert Keyword.get(ctx, :repo_root) == @physical_dir
    end
  end

  describe "Dispatch.resume_plan/5 for a virtual node" do
    test "short-circuits to the plain first-attempt plan (no restore, no base)" do
      # Even with resume facts and a crash retry present, a virtual node plans
      # as a first attempt: no durable restore and no git verification.
      spec =
        virtual_spec(
          pause_commit: "deadbeefdeadbeef",
          resume_current_commit: "cafebabecafebabe",
          resume_branch: "evogit-agent-T7-A3"
        )

      meta = meta(spec, retries: 2, crash_commit: "0123456789abcdef")

      plan = Dispatch.resume_plan(meta.id, spec, meta, @physical_dir, 2)

      assert plan.spec == spec
      assert plan.meta == meta
      assert plan.worktree_resume_from == nil
      assert plan.persistent_state == false
      assert plan.restore_agent_state == false
      assert plan.resume_kind == nil
      assert plan.branch == nil
    end
  end
end
