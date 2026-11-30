defmodule EvoGit.AgentScheduler.InteractiveRootWorkspaceTest do
  @moduledoc """
  `EvoGit.AgentScheduler.InteractiveRoot` — the ONE definition of the
  interactive-root session shape — must admit the READ-ONLY project-scoped
  Assistant of `docs/workspace-model.md` §3 while keeping the plain
  `/assistant` shape and refusing every writable/forged variant.

  Rows are built DIRECTLY (no `SessionOpts.build/1`) and inserted RAW, so no
  fixture emits an `:agent_registered` broadcast on the shared `"agents"` topic.
  Each row is keyed by this module's per-test unique id (`9_920_000 +`,
  deleted in `on_exit`), which keeps the module `async: true`.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Agent.SubagentSchemas
  alias EvoGit.Agent.WorkspaceScope
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.InteractiveRoot
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.Agents.SelfReflective
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace

  @agent_id_base 9_920_000
  @point "vct:///workspaces/demo"

  describe "session_meta?/3 admits exactly two shapes" do
    test "the READ-ONLY project-scoped Assistant is admitted by session_meta?/3 and live?/3" do
      agent_id = unique_agent_id()
      task_id = "interactive-workspace-#{agent_id}"
      session = live_holder(agent_id)

      put_rows(agent_id, task_id, session, read_only_spec())

      assert InteractiveRoot.session_meta?(meta(agent_id), task_id)
      assert InteractiveRoot.session_meta?(meta(agent_id), task_id, session)
      assert InteractiveRoot.live?(agent_id, task_id)
      assert InteractiveRoot.live?(agent_id, task_id, session)
    end

    test "the plain repo-less /assistant shape is still admitted (regression pin)" do
      agent_id = unique_agent_id()
      task_id = "interactive-plain-#{agent_id}"
      session = live_holder(agent_id)

      put_rows(agent_id, task_id, session, plain_spec())

      assert InteractiveRoot.session_meta?(meta(agent_id), task_id)
      assert InteractiveRoot.live?(agent_id, task_id)
    end
  end

  describe "session_meta?/3 refuses every other workspace shape" do
    test "member worktrees tracked on an otherwise read-only shape are refused" do
      agent_id = unique_agent_id()
      task_id = "interactive-member-worktrees-#{agent_id}"
      session = live_holder(agent_id)

      spec = read_only_spec(member_worktrees: %{"m1" => "/tmp/evogit-member-wt"})
      put_rows(agent_id, task_id, session, spec)

      refute InteractiveRoot.session_meta?(meta(agent_id), task_id)
      refute InteractiveRoot.live?(agent_id, task_id)
    end

    test "the WRITABLE workspace run is refused" do
      agent_id = unique_agent_id()
      task_id = "interactive-writable-#{agent_id}"
      session = live_holder(agent_id)

      # Workspace facts and member worktrees, but NO `repo_less`: this is the
      # ordinary writable multi-repo run.
      put_rows(agent_id, task_id, session, writable_spec())

      refute InteractiveRoot.session_meta?(meta(agent_id), task_id)
      refute InteractiveRoot.live?(agent_id, task_id)
    end

    test "a workspace point that disagrees with :workspace_point is refused" do
      agent_id = unique_agent_id()
      task_id = "interactive-point-mismatch-#{agent_id}"
      session = live_holder(agent_id)

      spec =
        read_only_spec(
          workspace_point: "vct:///workspaces/other",
          vct_point: "vct:///workspaces/other"
        )

      put_rows(agent_id, task_id, session, spec)

      refute InteractiveRoot.session_meta?(meta(agent_id), task_id)
      refute InteractiveRoot.live?(agent_id, task_id)
    end

    test "workspace facts with an empty member list are refused" do
      agent_id = unique_agent_id()
      task_id = "interactive-empty-members-#{agent_id}"
      session = live_holder(agent_id)

      spec = read_only_spec(workspace: empty_workspace())
      put_rows(agent_id, task_id, session, spec)

      refute InteractiveRoot.session_meta?(meta(agent_id), task_id)
      refute InteractiveRoot.live?(agent_id, task_id)
    end
  end

  describe "the read-only workspace session has no writable-subagent surface" do
    test "SelfReflective declares no subagent module and exposes no spawn tool" do
      assert SelfReflective.subagent_modules() == []
      assert SubagentSchemas.tools(SelfReflective) == []

      names = Enum.map(SelfReflective.available_tools(), & &1.name)
      refute Enum.any?(names, &String.starts_with?(&1, "subagent_"))
    end
  end

  describe "EvoGit.Agent.WorkspaceScope.read_only_workspace/1" do
    test "reads the workspace facts from a spec, a keyword opts list and a plain map" do
      workspace = workspace()

      assert %Workspace{point: @point} = WorkspaceScope.read_only_workspace(read_only_spec())
      assert WorkspaceScope.read_only_session?(read_only_spec())

      opts = [
        repo_less: true,
        workspace: Workspace.to_map(workspace),
        workspace_point: @point
      ]

      assert %Workspace{point: @point} = WorkspaceScope.read_only_workspace(opts)
      assert WorkspaceScope.read_only_session?(opts)

      map = %{
        repo_less: true,
        workspace: Workspace.to_map(workspace),
        vct_point: @point
      }

      assert %Workspace{point: @point} = WorkspaceScope.read_only_workspace(map)

      # A decoded persisted opt may be string-keyed.
      string_keyed = %{
        "repo_less" => true,
        "workspace" => Workspace.to_map(workspace),
        "vct_point" => @point
      }

      assert %Workspace{point: @point} = WorkspaceScope.read_only_workspace(string_keyed)
    end

    test "answers nil for a writable run, a point mismatch and garbage" do
      refute WorkspaceScope.read_only_session?(writable_spec())

      mismatched =
        read_only_spec(
          workspace_point: "vct:///workspaces/other",
          vct_point: "vct:///workspaces/other"
        )

      assert WorkspaceScope.read_only_workspace(mismatched) == nil

      assert WorkspaceScope.read_only_workspace(nil) == nil
      assert WorkspaceScope.read_only_workspace("garbage") == nil
      assert WorkspaceScope.read_only_workspace(%{}) == nil
      refute WorkspaceScope.read_only_session?(%{repo_less: true, workspace: %{}})
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp plain_spec do
    %AgentSpec{
      agent_module: SelfReflective,
      context_node: %ContextNode{path: ".", repo: "/tmp/evogit-fixture"},
      objective: "fixture",
      repo_id: "primary",
      foreign_repos: [],
      phylo_node: nil,
      opts: [repo_less: true, session_mode: :interactive]
    }
  end

  # The READ-ONLY project-scoped Assistant shape: workspace facts plus
  # `repo_less`, the matching point, and NO member worktree.
  defp read_only_spec(opts \\ []) do
    base = [
      repo_less: true,
      session_mode: :interactive,
      workspace: Workspace.to_map(workspace()),
      workspace_point: @point,
      vct_point: @point
    ]

    opts = Keyword.merge(base, opts)

    %AgentSpec{
      agent_module: SelfReflective,
      context_node: %ContextNode{path: "./", repo: "/tmp/evogit-workspace"},
      objective: "fixture",
      repo_id: "primary",
      foreign_repos: [],
      phylo_node: nil,
      workspace: Workspace.from_opts(Keyword.get(opts, :workspace)),
      opts: opts
    }
  end

  # The WRITABLE workspace run: workspace facts, member worktrees, no `repo_less`.
  defp writable_spec do
    workspace = workspace()

    %AgentSpec{
      agent_module: SelfReflective,
      context_node: %ContextNode{path: "./", repo: "/tmp/evogit-workspace"},
      objective: "fixture",
      repo_id: "primary",
      foreign_repos: [],
      phylo_node: nil,
      workspace: workspace,
      opts: [
        session_mode: :interactive,
        workspace: Workspace.to_map(workspace),
        vct_point: @point,
        member_worktrees: %{"m1" => "/tmp/evogit-member-wt"}
      ]
    }
  end

  defp workspace do
    %Workspace{
      point: @point,
      slug: "demo",
      name: "Demo",
      path: "/tmp/evogit-workspace",
      members: [
        %Workspace.Member{
          id: "m1",
          role: "primary",
          name: "m1",
          path: "/tmp/evogit-m1",
          point: "vct:///projects/m1"
        }
      ]
    }
  end

  defp empty_workspace do
    %Workspace{point: @point, slug: "demo", name: "Demo", path: "/tmp/evogit-workspace"}
  end

  # PRODUCTION-SHAPED rows keyed by this module's unique id, inserted RAW.
  defp put_rows(agent_id, task_id, session_pid, spec) do
    meta = %SchedMeta{
      id: agent_id,
      depth: 0,
      parent_id: nil,
      result_sent: false,
      mode: :interactive,
      task_id: task_id,
      session_pid: session_pid,
      status: :awaiting_input,
      spec: spec
    }

    :ets.insert(:evogit_sched_meta, {agent_id, meta})

    :ets.insert(
      :evogit_agent_summary,
      {agent_id,
       %AgentState{
         context_node: %ContextNode{path: "./", repo: "[system]"},
         llm_model: nil,
         max_retries: 3,
         max_depth: nil,
         parent_id: nil,
         repo_id: "primary",
         foreign_repos: [],
         mode: :interactive,
         status: :awaiting_input
       }}
    )
  end

  defp meta(agent_id) do
    [{^agent_id, meta}] = :ets.lookup(:evogit_sched_meta, agent_id)
    meta
  end

  defp live_holder(agent_id) do
    session =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn ->
      delete_row(:evogit_sched_meta, agent_id)
      delete_row(:evogit_agent_summary, agent_id)
      send(session, :stop)
    end)

    session
  end

  defp delete_row(table, id) do
    if :ets.whereis(table) != :undefined, do: :ets.delete(table, id)
    :ok
  end

  defp unique_agent_id, do: @agent_id_base + System.unique_integer([:positive])
end
