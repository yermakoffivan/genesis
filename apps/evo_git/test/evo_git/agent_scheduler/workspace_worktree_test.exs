defmodule EvoGit.AgentScheduler.WorkspaceWorktreeTest do
  @moduledoc """
  Pins `EvoGit.AgentScheduler.WorkspaceWorktree`: a workspace agent runs in a
  REAL git worktree of the VCT ROOT repository, and its
  `<worktree>/workspaces/<slug>` directory carries one directory symlink per
  reached member plus the workspace's own `CONTEXT.md` as a regular file.

  Real temp git repositories and the REAL create pipeline
  (`Worktrees.prepare_new_worktree/5`) are used; only the LLM and the scheduler
  session are absent, because no agent runs here. Every fixture passes its own
  `:vct_root`, so the real data dir is never touched.

  `async: false`: the WorktreeManager is a named GenServer with shared state and
  the CoW flag is a global persistent term (disabled so every create takes the
  plain `git worktree add` path, like `worktrees_test.exs`).
  """

  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.AgentState
  alias EvoGit.AgentScheduler.SchedMeta
  alias EvoGit.AgentScheduler.Store
  alias EvoGit.AgentScheduler.Worktrees
  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.Workspace

  defmodule DummyAgent do
    @moduledoc false
  end

  @context_content "# Workspace\n\nThe workspace's own context contract.\n"

  setup_all do
    EvoGit.Adapters.CowWorktree.disable()
    on_exit(fn -> :persistent_term.erase(:evogit_cow_worktree_enabled) end)
    :ok
  end

  setup do
    ensure_ets_table(:evogit_agent_summary)
    ensure_ets_table(:evogit_sched_meta)

    tmp = Path.join(System.tmp_dir!(), "evogit_ws_worktree_#{unique()}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, tmp: tmp}
  end

  describe "ensure/5 creates a real worktree of the VCT root repository" do
    test "the worktree is a git worktree of the VCT repo on the agent branch", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")
      beta = init_repo!(tmp, "member-beta")
      {workspace, context_content} = workspace_fixture(tmp, [alpha, beta])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      member_worktrees = member_worktree_targets([alpha, beta], 1)

      assert {:ok, facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktrees
               )

      # The worktree path is the task-scoped VCT-root worker path.
      assert facts.vct_root == vct.path
      assert facts.slug == workspace.slug
      assert facts.branch == "evogit-agent-T1-A1"

      assert facts.worktree ==
               Path.join([vct.path, ".genesis/workers", "worker_T1_A1"])

      assert WorkspaceWorktree.exist?(facts.worktree)

      # It is a REAL linked worktree of the VCT repository ...
      assert {:ok, toplevel} = Git.run(["rev-parse", "--show-toplevel"], facts.worktree)
      assert same_path?(toplevel, facts.worktree)

      # ... checked out on the agent's branch ...
      assert {:ok, "evogit-agent-T1-A1"} =
               Git.run(["rev-parse", "--abbrev-ref", "HEAD"], facts.worktree)

      # ... and NOT inside any member repository.
      for member <- [alpha, beta] do
        refute String.starts_with?(Path.expand(facts.worktree), Path.expand(member.path) <> "/")
      end

      # The base names the VCT repository commit the worktree was created from.
      assert facts.base == vct.sha

      # The workspace directory lives INSIDE the worktree.
      assert facts.workspace_dir ==
               Path.join([facts.worktree, "workspaces", workspace.slug])

      assert File.dir?(facts.workspace_dir)

      # The context fixture is what the fixture wrote.
      assert File.read!(Path.join(facts.workspace_dir, "CONTEXT.md")) == context_content
    end

    test "a second ensure/5 call REUSES the existing worktree", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)
      member_worktrees = member_worktree_targets([alpha], 1)

      assert {:ok, first} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktrees
               )

      assert {:ok, second} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktrees
               )

      assert second.worktree == first.worktree
      assert second.branch == first.branch
      assert File.dir?(second.worktree)
      # The reuse path answers the worktree's own HEAD (the same VCT commit).
      assert second.base == first.base
    end
  end

  describe "the workspace directory" do
    test "holds one directory symlink per member and a REGULAR CONTEXT.md file", %{
      tmp: tmp
    } do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")
      beta = init_repo!(tmp, "member-beta")
      {workspace, context_content} = workspace_fixture(tmp, [alpha, beta])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 3, task_local_id: 2)

      targets = member_worktree_targets([alpha, beta], 3)

      assert {:ok, facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: targets
               )

      for {member_id, target} <- targets do
        link = Path.join(facts.workspace_dir, member_id)

        assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
        assert same_path?(File.read_link!(link), target)
      end

      context_path = Path.join(facts.workspace_dir, "CONTEXT.md")
      assert {:ok, %File.Stat{type: :regular}} = File.lstat(context_path)
      assert File.read!(context_path) == context_content
    end

    test "falls back to the VCT tree's own workspace CONTEXT.md when the workspace has no path",
         %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      # The workspace has no materialized directory: the source is the VCT
      # tree's `workspaces/<slug>/CONTEXT.md`.
      vct_context = Path.join([vct.path, "workspaces", workspace.slug, "CONTEXT.md"])
      File.mkdir_p!(Path.dirname(vct_context))
      File.write!(vct_context, @context_content)
      workspace = %{workspace | path: nil}

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      assert {:ok, facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktree_targets([alpha], 1)
               )

      assert File.read!(Path.join(facts.workspace_dir, "CONTEXT.md")) == @context_content
    end
  end

  describe "the VCT .gitignore" do
    test "gains the `.genesis/` line while preserving every existing line", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      File.write!(Path.join(vct.path, ".gitignore"), "projects/\nworkspaces/*/*\n")

      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      assert {:ok, _facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktree_targets([alpha], 1)
               )

      lines = File.read!(Path.join(vct.path, ".gitignore")) |> String.split("\n")

      assert "projects/" in lines
      assert "workspaces/*/*" in lines
      assert ".genesis/" in lines
    end

    test "is not rewritten when the line is already present", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      original = "projects/\n.genesis/\nworkspaces/*/*\n"
      File.write!(Path.join(vct.path, ".gitignore"), original)

      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      assert {:ok, _facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktree_targets([alpha], 1)
               )

      assert File.read!(Path.join(vct.path, ".gitignore")) == original
    end
  end

  describe "a VCT repository with no commit" do
    test "gets one initial commit and the worktree is still created", %{tmp: tmp} do
      vct = init_empty_repo!(tmp, "vct-empty")
      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      assert {:ok, facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktree_targets([alpha], 1)
               )

      assert {:ok, head} = Git.rev_parse(vct.path)
      assert head != ""
      assert facts.base == head
      assert {:ok, _} = Git.rev_parse(facts.worktree)
      assert File.dir?(facts.workspace_dir)
    end
  end

  describe "destroy/2" do
    test "removes the worktree but KEEPS its branch", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")
      {workspace, _context} = workspace_fixture(tmp, [alpha])

      agent_id = unique_agent_id()
      spec = workspace_spec(workspace)
      meta = put_agent_rows!(agent_id, spec, vct.path, task_number: 1, task_local_id: 1)

      assert {:ok, facts} =
               WorkspaceWorktree.ensure(workspace, spec, meta, agent_id,
                 vct_root: vct.path,
                 member_worktrees: member_worktree_targets([alpha], 1)
               )

      assert File.dir?(facts.worktree)
      branch_ref = "refs/heads/#{facts.branch}"
      assert {:ok, _sha} = Git.rev_parse(vct.path, branch_ref)

      assert :ok = WorkspaceWorktree.destroy(facts, vct_root: vct.path)

      refute File.exists?(facts.worktree)

      assert {:ok, listing} = Git.run(["worktree", "list", "--porcelain"], vct.path)
      refute listing =~ facts.worktree

      # The branch carries the workspace CONTEXT.md commits: it survives.
      assert {:ok, _sha} = Git.rev_parse(vct.path, branch_ref)
    end

    test "refuses a path outside the VCT workers root", %{tmp: tmp} do
      vct = init_repo!(tmp, "vct")
      outside = Path.join(tmp, "outside-worktree")
      File.mkdir_p!(outside)

      assert :ok = WorkspaceWorktree.destroy(%{worktree: outside, vct_root: vct.path})

      assert File.dir?(outside)
    end
  end

  describe "framework_root?/2" do
    test "refuses the VCT root, its .genesis and an ancestor; allows agent and member paths", %{
      tmp: tmp
    } do
      vct = init_repo!(tmp, "vct")
      alpha = init_repo!(tmp, "member-alpha")

      assert WorkspaceWorktree.framework_root?(vct.path, vct_root: vct.path)

      assert WorkspaceWorktree.framework_root?(Path.join(vct.path, ".genesis"),
               vct_root: vct.path
             )

      assert WorkspaceWorktree.framework_root?(tmp, vct_root: vct.path)

      worker = Path.join([vct.path, ".genesis/workers", "worker_T1_A1"])

      refute WorkspaceWorktree.framework_root?(worker, vct_root: vct.path)
      refute WorkspaceWorktree.framework_root?(alpha.path, vct_root: vct.path)

      refute WorkspaceWorktree.framework_root?(Path.join(vct.path, "workspaces"),
               vct_root: vct.path
             )

      # TOTAL on garbage input.
      refute WorkspaceWorktree.framework_root?(nil, vct_root: vct.path)
      refute WorkspaceWorktree.framework_root?(:not_a_path, vct_root: vct.path)
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp init_repo!(tmp, name) do
    path = Path.join(tmp, name)
    File.mkdir_p!(path)
    assert {:ok, _} = Git.init(path)
    File.write!(Path.join(path, "README.md"), "# #{name}\n")
    assert {:ok, _} = Git.add(path, "README.md")
    assert {:ok, _} = Git.commit(path, "initial")
    assert {:ok, sha} = Git.rev_parse(path)
    %{id: name, path: path, sha: sha}
  end

  defp init_empty_repo!(tmp, name) do
    path = Path.join(tmp, name)
    File.mkdir_p!(path)
    assert {:ok, _} = Git.init(path)
    %{id: name, path: path}
  end

  # One workspace over real member repositories, with a physical directory that
  # carries its own CONTEXT.md fixture.
  defp workspace_fixture(tmp, repo_members) do
    context_content = @context_content <> "\nfixture #{unique()}\n"

    physical = Path.join(tmp, "workspace-physical-#{unique()}")
    File.mkdir_p!(physical)
    File.write!(Path.join(physical, "CONTEXT.md"), context_content)

    slug = "worktree-#{unique()}"

    members =
      repo_members
      |> Enum.with_index()
      |> Enum.map(fn {repo, index} ->
        role = if index == 0, do: "primary", else: "member"

        %Workspace.Member{
          id: repo.id,
          role: role,
          name: repo.id,
          path: repo.path,
          point: "vct:///projects/#{repo.id}"
        }
      end)

    workspace = %Workspace{
      point: "vct:///workspaces/#{slug}",
      slug: slug,
      name: "Workspace Worktree Test",
      description: nil,
      path: physical,
      members: members
    }

    {workspace, context_content}
  end

  # One plain directory per member at the exact path a member worktree would
  # occupy in the VCT-root worktree's task-scoped naming.
  defp member_worktree_targets(repo_members, task_number) do
    Enum.reduce(repo_members, %{}, fn repo, acc ->
      target = Path.join(Worktrees.workers_dir(repo.path), "worker_T#{task_number}_A1")
      File.mkdir_p!(target)
      Map.put(acc, repo.id, target)
    end)
  end

  defp workspace_spec(workspace) do
    AgentSpec.new(
      %ContextNode{path: "./", repo: workspace.path},
      nil,
      DummyAgent,
      "workspace objective",
      workspace: Workspace.to_map(workspace)
    )
  end

  # Writes the two ETS rows the create pipeline reads and answers the meta it
  # stored (with the requested task number).
  defp put_agent_rows!(agent_id, spec, repo_root, opts) do
    task_local_id = Keyword.fetch!(opts, :task_local_id)
    task_number = Keyword.fetch!(opts, :task_number)

    meta = %SchedMeta{
      id: agent_id,
      depth: 0,
      spec: spec,
      retries: 0,
      task_number: task_number,
      task_id: "workspace-worktree-#{unique()}"
    }

    Store.put_agent_state(agent_id, %AgentState{
      context_node: %ContextNode{path: "./", repo: repo_root},
      llm_model: "test:model",
      max_retries: 3,
      max_depth: 8,
      repo_root: repo_root,
      task_local_id: task_local_id
    })

    Store.put_sched_meta(agent_id, meta)
    on_exit(fn -> delete_agent_rows(agent_id) end)
    meta
  end

  defp delete_agent_rows(agent_id) do
    if :ets.whereis(:evogit_agent_summary) != :undefined,
      do: :ets.delete(:evogit_agent_summary, agent_id)

    if :ets.whereis(:evogit_sched_meta) != :undefined,
      do: :ets.delete(:evogit_sched_meta, agent_id)
  end

  defp ensure_ets_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :named_table, :public])
    end
  end

  # tmp dirs may sit behind a symlinked root; compare expanded spellings and
  # accept git's own resolved spelling as well.
  defp same_path?(left, right) do
    Path.expand(left) == Path.expand(right) or Path.expand(left) == String.trim(to_string(right))
  end

  defp unique, do: :erlang.unique_integer([:positive])
  defp unique_agent_id, do: 9_500_000 + :erlang.unique_integer([:positive])
end
