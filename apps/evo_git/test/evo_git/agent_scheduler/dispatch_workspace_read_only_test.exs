defmodule EvoGit.AgentScheduler.DispatchWorkspaceReadOnlyTest do
  @moduledoc """
  `EvoGit.AgentScheduler.Dispatch` for the READ-ONLY project-scoped Assistant
  (`docs/workspace-model.md` §3): its repo root is the workspace's PHYSICAL
  directory (so `./<member-id>/…` reads reach a real repository), the plain
  repo-less `/assistant` still resolves `"[system]"`, and a workspace whose own
  `"path"` is blank falls back to the spec's context-node repo.

  A read-only workspace session is FORCED non-persistent and has no
  single-valued git history, so its resume plan is the plain first-attempt
  shape (`persistent_state: false`, `branch: nil`).
  """

  use ExUnit.Case, async: true

  alias EvoGit.AgentScheduler.Dispatch
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.State
  alias EvoGit.AgentSpec
  alias EvoGit.Agents.SelfReflective
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace

  @point "vct:///workspaces/demo"

  describe "resolve_agent_repo_root/2 for a READ-ONLY workspace session" do
    test "returns the workspace's physical directory, never the context-node repo" do
      spec =
        read_only_spec(%Workspace{
          point: @point,
          slug: "demo",
          name: "Demo",
          path: "/home/user/workspace-physical",
          members: [member()]
        })

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "/home/user/workspace-physical"
    end

    test "the plain repo-less SelfReflective spec still resolves \"[system]\"" do
      spec = %AgentSpec{
        agent_module: SelfReflective,
        context_node: %ContextNode{path: "./", repo: "/tmp/evogit-fixture"},
        objective: "fixture",
        repo_id: "primary",
        foreign_repos: [],
        phylo_node: nil,
        opts: [repo_less: true, session_mode: :interactive]
      }

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "[system]"
    end

    test "a workspace with a blank physical path falls back to the context-node repo" do
      spec =
        read_only_spec(
          %Workspace{
            point: @point,
            slug: "demo",
            name: "Demo",
            path: nil,
            members: [member()]
          },
          context_repo: "/home/user/context-root"
        )

      assert Dispatch.resolve_agent_repo_root(spec, %State{}) == "/home/user/context-root"
    end
  end

  describe "resume_plan/5 for a READ-ONLY workspace session" do
    test "is the plain non-persistent first-attempt shape" do
      spec = read_only_spec(workspace())

      plan =
        Dispatch.resume_plan(
          1,
          spec,
          %SchedMeta{id: 1, depth: 0, spec: spec, task_id: "task", task_number: 1},
          "/home/user/workspace-physical",
          0
        )

      assert plan.spec == spec
      assert plan.persistent_state == false
      assert plan.branch == nil
      assert plan.restore_agent_state == false
      assert plan.resume_kind == nil
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp read_only_spec(workspace, opts \\ []) do
    context_repo = Keyword.get(opts, :context_repo, "/home/user/workspace-physical")

    %AgentSpec{
      agent_module: SelfReflective,
      context_node: %ContextNode{path: "./", repo: context_repo},
      objective: "fixture",
      repo_id: "primary",
      foreign_repos: [],
      phylo_node: nil,
      workspace: workspace,
      opts: [
        repo_less: true,
        session_mode: :interactive,
        workspace: Workspace.to_map(workspace),
        workspace_point: workspace.point,
        vct_point: workspace.point
      ]
    }
  end

  defp workspace do
    %Workspace{
      point: @point,
      slug: "demo",
      name: "Demo",
      path: "/home/user/workspace-physical",
      members: [member()]
    }
  end

  defp member do
    %Workspace.Member{
      id: "m1",
      role: "primary",
      name: "m1",
      path: "/home/user/repos/m1",
      point: "vct:///projects/m1"
    }
  end
end
