defmodule EvoGit.AgentScheduler.DispatchWorkspaceFactsTest do
  @moduledoc """
  A VCT WORKSPACE point must never be treated as an ordinary git repository.

  A workspace is a grouping of member repositories whose own directory lives in
  the VCT root repository (`<data_dir>/vct`), so a task admitted on
  `vct:///workspaces/<slug>` may only reach dispatch with its ADMITTED workspace
  facts attached (`spec.opts[:workspace]`, normalized by
  `EvoGit.AgentScheduler.WorkspaceDispatch.spec/1`). Without them there is no
  single repo to run in, and letting the runtime treat the point (or the VCT
  tree around it) as a repo root could `git init` inside the materialized VCT
  repository.

  These tests pin the refusal (`{:error, {:workspace_facts_missing, point}}`),
  that it happens BEFORE any ETS/store write, and that both the
  admitted-workspace path and every ordinary path stay unchanged.

  `async: true`: no test here creates or owns a named ETS table. The
  registration case uses its own high `next_agent_id` and only asserts on the
  rows for THAT id.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace

  # A valid `EvoGit.Agent` role. Nothing in this module runs it — these tests
  # exercise repo-root resolution and registration only.
  defmodule DummyAgent do
    use EvoGit.Agent

    def available_tools, do: []
  end

  @point "vct:///workspaces/demo"

  describe "resolve_agent_repo_root/2 refuses a workspace point without facts" do
    test "a raw point on the context node's repo is refused" do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: @point},
          nil,
          DummyAgent,
          "workspace objective"
        )

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "a raw point carried only by opts[:vct_point] is refused" do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: "/home/user/ordinary-repo"},
          nil,
          DummyAgent,
          "workspace objective",
          vct_point: @point
        )

      assert Keyword.get(spec.opts, :workspace) == nil

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "a raw point carried only by opts[:workspace_point] is refused" do
      spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "/home/user/ordinary-repo"},
        phylo_node: nil,
        agent_module: DummyAgent,
        objective: "workspace objective",
        repo_id: "primary",
        opts: [workspace_point: @point]
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "a %EvoGit.VCT.Path{} on the context node is refused as its canonical string" do
      spec = %AgentSpec{
        context_node: %ContextNode{
          path: "./",
          repo: %EvoGit.VCT.Path{segments: ["workspaces", "demo"]}
        },
        phylo_node: nil,
        agent_module: DummyAgent,
        objective: "workspace objective",
        repo_id: "primary"
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "the FIRST present channel wins" do
      spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "vct:///workspaces/other"},
        phylo_node: nil,
        agent_module: DummyAgent,
        objective: "workspace objective",
        repo_id: "primary",
        opts: [vct_point: @point]
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "a repo-less spec naming a workspace point is still refused" do
      # The refusal outranks the repo_less arm: a repo-less workspace session
      # without facts must not fall through to the "[system]" placeholder.
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: @point},
          nil,
          EvoGit.Agents.SelfReflective,
          "reflect",
          repo_less: true
        )

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) ==
               {:error, {:workspace_facts_missing, @point}}
    end

    test "a PROJECT point (not a workspace) is not refused" do
      # Only WORKSPACE points are grouping points; a project link resolves to an
      # ordinary repository path through the usual channels.
      spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "/home/user/primary"},
        phylo_node: %PhyloGraphNode{
          repo: "/home/user/primary/.genesis/workers/worker_T1_A1",
          base_commit: "abc123",
          current_commit: "abc123"
        },
        agent_module: DummyAgent,
        objective: "ordinary objective",
        repo_id: "primary",
        opts: [vct_point: "vct:///projects/primary"]
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "/home/user/primary"
    end
  end

  describe "resolve_agent_repo_root/2 with admitted workspace facts" do
    test "answers the workspace's physical directory", %{tmp_dir: dir} do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: @point},
          nil,
          DummyAgent,
          "workspace objective",
          workspace: workspace_map(dir),
          vct_point: @point
        )

      assert %Workspace{} = spec.workspace
      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == dir
    end
  end

  describe "resolve_agent_repo_root/2 for ordinary specs (unchanged)" do
    test "an ordinary repo spec resolves its repo root" do
      spec = %AgentSpec{
        context_node: %ContextNode{path: "./", repo: "/home/user/primary"},
        phylo_node: %PhyloGraphNode{
          repo: "/home/user/primary/.genesis/workers/worker_T1_A1",
          base_commit: "abc123",
          current_commit: "abc123"
        },
        agent_module: DummyAgent,
        objective: "ordinary objective",
        repo_id: "primary"
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "/home/user/primary"
    end

    test "a plain repo-less spec still resolves without a workspace point" do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: "/tmp"},
          nil,
          EvoGit.Agents.SelfReflective,
          "reflect on the codebase",
          repo_less: true
        )

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "[system]"
    end
  end

  describe "register_agent/8 refuses before writing anything" do
    @refusal_id 90_000_001

    test "returns the refusal and writes no ETS row for the would-be agent id" do
      spec =
        AgentSpec.new(
          %ContextNode{path: "./", repo: @point},
          nil,
          DummyAgent,
          "workspace objective",
          # A locked legacy selection skips the user model-selection script, so
          # this test asserts on the repo-root refusal and nothing else.
          model_id_locked: true
        )

      state = %State{next_agent_id: @refusal_id}

      assert Dispatch.register_agent(state, spec, nil, nil, 0, "task-refusal", 1) ==
               {:error, {:workspace_facts_missing, @point}}

      # Nothing was written: the refusal sits BEFORE every `Store.put_*` and
      # every counter mutation, so even the id this call would have used is
      # untouched.
      assert Store.get_sched_meta(@refusal_id) == :error
      assert Store.get_agent_state(@refusal_id) == :error
    end
  end

  defp workspace_map(path) do
    Workspace.to_map(%Workspace{
      point: @point,
      slug: "demo",
      name: "Demo",
      path: path,
      members: [
        %Workspace.Member{
          id: "alpha",
          role: "primary",
          name: "alpha",
          path: Path.join(path, "alpha"),
          point: "vct:///projects/alpha"
        }
      ]
    })
  end
end
