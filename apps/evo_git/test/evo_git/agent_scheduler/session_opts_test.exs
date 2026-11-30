defmodule EvoGit.AgentScheduler.SessionOptsTest do
  @moduledoc """
  Pins the OPTION THREADING of `EvoGit.AgentScheduler.SessionOpts.build/1` — the
  pure `keyword() -> %EvoGit.AgentSpec{}` seam behind
  `EvoGit.AgentScheduler.start_session/1`.

  Two shapes are covered: a REPO-BACKED session (`:path` at a real git repo, so
  the spec is anchored on a `%EvoGit.Core.PhyloGraphNode{}` at HEAD) and a
  REPO-LESS one (`repo_less: true`, no `:path`, so `phylo_node` is `nil`).

  A THIRD `:path` form is a VCT POINT (`"vct:…"`), resolved ONCE at build time
  through `EvoGit.VCT.executable_location/1` in the CALLING process — so the
  isolated stack a test boots through `EvoGit.VCTTest.Helpers.start_stack/1`
  (the `:evogit_vct_server` process-dictionary seam) is what the builder sees.
  A WORKSPACE point is a WORKSPACE RUN (one writable worktree per member), which
  an interactive session cannot express yet, so it is refused ONCE with
  `{:error, :workspace_session_unsupported}`; a PROJECT point builds an ordinary
  repo session in the OS path it binds, and an unresolvable point is refused
  ONCE and TOTALly with the SUPPLIED spelling.

  ## What is pinned here

    * `:persistent_state` — the boolean that enables the durable per-agent
      checkpoints in `agent_state.sqlite` — reaches `%EvoGit.AgentSpec{}.opts`
      VERBATIM in BOTH shapes (`true` repo-backed, `false` repo-less). It is the
      scheduler-side half of the durability contract: if this builder dropped
      the key, `EvoGit.Agent.Session.Setup.build_initial_state/3` would fall back
      to its `true` default and a task opt-out would silently stop working.
    * every other documented forwarded key (`:task_id`, `:model_id`, `:archive`,
      `:attachments`, `:quality_level`, `:foreign_repos`, `:repo_notes`,
      `:notify`) arrives with its exact value, and `:repo_notes` /
      `:foreign_repos` are ALSO hoisted onto the struct by `AgentSpec.new/5`.
    * the keys the builder CONSUMES (`:agent_module`, `:objective`, `:path`,
      `:node_path`, `:depth`, `:parent_id`) never leak into the spec opts.
    * `:session_mode` is normalized, not forwarded as given: `"interactive"`
      arrives as the atom `:interactive`.

  ## Why `async: true`

  Nothing here touches a BEAM global: the builder is a pure function, the git
  fixture is a private `@moduletag :tmp_dir` directory per test, and no
  scheduler is started and no app env is written. The only cross-process write
  is the `EvoGit.GitEnv` identity memo, keyed by that unique per-test repo path.
  The VCT sections boot a per-test isolated `EvoGit.Store` + `EvoGit.VCT` stack
  (`EvoGit.VCTTest.Helpers`, its own PubSub and its own `<data_dir>/vct` root)
  and reach it through the `:evogit_vct_server` process-dictionary seam, never
  the app-global singletons.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.Adapters.Git
  alias EvoGit.AgentScheduler.SessionOpts
  alias EvoGit.AgentSpec
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.VCT

  @moduletag :tmp_dir

  @attachments [
    %{"type" => "image", "name" => "a.png", "media_type" => "image/png", "data" => "AAAA"}
  ]

  # A minimal `EvoGit.Agent` role: `build/1` only needs a module that implements
  # the behaviour, and `AgentSpec` stores the module verbatim.
  #
  # Defined ABOVE the test module on purpose: `mix test` starts the async ExUnit
  # runner before every file finishes loading, so a helper defined AFTER an
  # `async: true` test module can be unloaded when its first test runs.
  defmodule StubAgent do
    use EvoGit.Agent

    @doc "The role's fixed system prompt."
    def system_prompt, do: "You are the session-opts test role."

    @doc "No tools: the builder never inspects the tool set."
    def available_tools, do: []
  end

  describe "build/1 forwards :persistent_state (repo-backed)" do
    test "keeps :persistent_state and every documented forwarded key, drops the consumed ones",
         %{tmp_dir: tmp_dir} do
      repo = Path.join(tmp_dir, "repo")
      File.mkdir_p!(repo)
      {:ok, head_sha} = init_repo(repo)

      opts = [
        agent_module: StubAgent,
        objective: "session opts objective",
        path: repo,
        task_id: "task-opts-1",
        model_id: "opts-profile",
        archive: true,
        attachments: @attachments,
        quality_level: :high,
        persistent_state: true,
        foreign_repos: [],
        repo_notes: "notes block",
        notify: {self(), :tag},
        session_mode: "interactive",
        model_id_locked: true
      ]

      assert {:ok, %AgentSpec{} = spec} = SessionOpts.build(opts)

      # The headline forwarding: the durability flag is NOT swallowed.
      assert Keyword.get(spec.opts, :persistent_state) == true

      # Every documented forwarded key, with its exact value.
      assert Keyword.get(spec.opts, :task_id) == "task-opts-1"
      assert Keyword.get(spec.opts, :model_id) == "opts-profile"
      assert Keyword.get(spec.opts, :model_id_locked) == true
      assert Keyword.get(spec.opts, :archive) == true
      assert Keyword.get(spec.opts, :attachments) == @attachments
      assert Keyword.get(spec.opts, :quality_level) == :high
      assert Keyword.get(spec.opts, :repo_notes) == "notes block"
      assert Keyword.get(spec.opts, :foreign_repos) == []
      assert Keyword.get(spec.opts, :notify) == {self(), :tag}

      # `:session_mode` is normalized (the string form is never forwarded).
      assert Keyword.get(spec.opts, :session_mode) == :interactive

      # Consumed keys are never forwarded.
      for key <- [:agent_module, :objective, :path, :node_path, :depth, :parent_id] do
        refute Keyword.has_key?(spec.opts, key),
               "expected consumed key #{inspect(key)} to be absent"
      end

      # Struct-level shape: the hoisted fields plus a real temporal anchor.
      assert spec.agent_module == StubAgent
      assert spec.objective == "session opts objective"
      assert spec.repo_id == "primary"
      assert spec.repo_notes == "notes block"
      assert spec.foreign_repos == []
      assert %PhyloGraphNode{repo: ^repo, base_commit: ^head_sha} = spec.phylo_node
      assert spec.context_node.path == "./"
      assert spec.context_node.repo == repo
    end
  end

  describe "build/1 forwards :persistent_state (repo-less)" do
    test "forwards :persistent_state: false and keeps the repo-less system shape",
         %{tmp_dir: _tmp_dir} do
      opts = [
        agent_module: StubAgent,
        objective: "repo-less objective",
        repo_less: true,
        task_id: "task-opts-2",
        persistent_state: false
      ]

      assert {:ok, %AgentSpec{} = spec} = SessionOpts.build(opts)

      assert Keyword.get(spec.opts, :persistent_state) == false
      assert Keyword.get(spec.opts, :repo_less) == true
      assert Keyword.get(spec.opts, :task_id) == "task-opts-2"
      assert spec.phylo_node == nil
      assert spec.context_node.repo == "[system]"

      for key <- [:agent_module, :objective, :path, :node_path, :depth, :parent_id] do
        refute Keyword.has_key?(spec.opts, key),
               "expected consumed key #{inspect(key)} to be absent"
      end
    end
  end

  describe "build/1 no longer has a read-only shape" do
    test "a bare (non-point) directory path builds an ORDINARY repo session",
         %{tmp_dir: tmp_dir} do
      # The retired `virtual_node` marker used to short-circuit git validation
      # and build a phylo-less spec. There is no such shape any more: an
      # ordinary directory is validated like every other repo path.
      repo = Path.join(tmp_dir, "repo")
      File.mkdir_p!(repo)
      {:ok, head_sha} = init_repo(repo)

      opts = [
        agent_module: StubAgent,
        objective: "ordinary objective",
        path: repo,
        task_id: "task-ordinary-1"
      ]

      assert {:ok, %AgentSpec{} = spec} = SessionOpts.build(opts)

      assert %PhyloGraphNode{repo: ^repo, base_commit: ^head_sha} = spec.phylo_node
      assert spec.context_node.repo == repo
      assert Keyword.get(spec.opts, :task_id) == "task-ordinary-1"
      refute Keyword.has_key?(spec.opts, :workspace)
      refute Keyword.has_key?(spec.opts, :workspace_point)
    end

    test "a STRING-keyed :vct_point (a decoded persisted row) is forwarded verbatim",
         %{tmp_dir: tmp_dir} do
      repo = Path.join(tmp_dir, "repo")
      File.mkdir_p!(repo)
      {:ok, _head_sha} = init_repo(repo)

      opts = [
        {"vct_point", "vct:///projects/demo"},
        agent_module: StubAgent,
        objective: "ordinary objective",
        path: repo
      ]

      assert {:ok, %AgentSpec{} = spec} = SessionOpts.build(opts)

      # A plain `:path` is an ordinary repo session: the point is forwarded as
      # the prompt teaching fact, never turned into a workspace shape.
      assert %PhyloGraphNode{repo: ^repo} = spec.phylo_node
      # A STRING key is not an atom, so it stays the raw proplist entry the
      # decoded row carried.
      assert List.keyfind(spec.opts, "vct_point", 0) == {"vct_point", "vct:///projects/demo"}
      refute Keyword.has_key?(spec.opts, :workspace)
    end
  end

  # A `:path` that is a VCT POINT is resolved ONCE at build time through
  # `EvoGit.VCT.executable_location/1` in the CALLING process, so the isolated
  # stack these tests boot is the one the builder resolves against.
  describe "build/1 with a VCT point :path" do
    test "a WORKSPACE point is refused as :workspace_session_unsupported",
         %{tmp_dir: tmp} do
      %{stack: stack, workspace: workspace, physical_dir: physical_dir} =
        workspace_fixture!(tmp)

      # The workspace resolved (its physical directory exists inside this
      # stack's own materialized tree), so the refusal is about the SHAPE an
      # interactive session cannot express — one writable worktree per member —
      # never about a missing location.
      assert String.starts_with?(physical_dir, stack.data_dir)
      assert File.dir?(physical_dir)

      opts =
        base_opts(workspace.point,
          session_mode: "interactive",
          task_id: "task-vct-workspace-1"
        )

      # The reason is its OWN shape (NOT wrapped in `:invalid_session_opts`), so
      # the dashboard can phrase it as "not supported yet" rather than "bad
      # input", and it is answered ONCE at build time.
      assert SessionOpts.build(opts) == {:error, :workspace_session_unsupported}
    end

    test "a workspace point is refused whatever the caller asks for", %{tmp_dir: tmp} do
      %{workspace: workspace} = workspace_fixture!(tmp)

      for extra <- [
            [persistent_state: true],
            [repo_less: true],
            [session_mode: "oneshot"],
            [task_id: "task-vct-workspace-2", model_id: "some-profile"]
          ] do
        assert SessionOpts.build(base_opts(workspace.point, extra)) ==
                 {:error, :workspace_session_unsupported},
               "expected the refusal for #{inspect(extra)}"
      end
    end

    test "a PROJECT point builds an ordinary repo spec in the OS path it binds",
         %{tmp_dir: tmp} do
      _stack = start_stack(tmp)
      unique = System.unique_integer([:positive])

      repo = dir!(Path.join(tmp, "repo"))
      {:ok, head_sha} = init_repo(repo)
      {:ok, link} = VCT.ensure_link("vct:///projects/repo-#{unique}", repo)

      opts = base_opts(link.point, task_id: "task-vct-project-1")
      assert {:ok, %AgentSpec{} = spec} = SessionOpts.build(opts)

      # A project link executes in the OS path it binds — an ordinary temporal
      # anchor, never a workspace run.
      assert %PhyloGraphNode{repo: ^repo, base_commit: ^head_sha} = spec.phylo_node
      assert spec.context_node.repo == repo

      # The canonical point is forwarded so the prompt teaching section can name
      # it; the workspace facts are NOT invented.
      assert Keyword.get(spec.opts, :vct_point) == link.point
      refute Keyword.has_key?(spec.opts, :workspace)
      refute Keyword.has_key?(spec.opts, :workspace_point)
      assert Keyword.get(spec.opts, :task_id) == "task-vct-project-1"
    end

    test "a PROJECT point on a NON-git directory is refused as :not_a_git_repo",
         %{tmp_dir: tmp} do
      _stack = start_stack(tmp)
      unique = System.unique_integer([:positive])

      # Deliberately not a git repository (and not a workspace): the ordinary
      # repo branch keeps `PhyloGraphNode.current_head/1`'s refusal. It must live
      # OUTSIDE the ExUnit `tmp_dir`, which sits inside this project's own
      # checkout — `git` resolves the ENCLOSING repo from any child directory, so
      # a "plain" directory in there is still a git repository as far as the
      # temporal anchor is concerned.
      plain_dir = non_git_dir!("plain")
      {:ok, link} = VCT.ensure_link("vct:///projects/plain-#{unique}", plain_dir)

      assert {:error, {:invalid_session_opts, {:not_a_git_repo, ^plain_dir, _reason}}} =
               SessionOpts.build(base_opts(link.point))
    end

    test "an unparseable, absent or unreachable point is refused with the SUPPLIED spelling",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      unique = System.unique_integer([:positive])

      # `"vct:garbage"` keeps the `vct:` prefix rule, so it is routed through the
      # resolver and refused instead of treated as an OS path.
      assert_unresolvable("vct:garbage")

      # A well-formed point with no link row.
      absent = "vct:///projects/absent-#{unique}"
      assert_unresolvable(absent)

      # A dead VCT server degrades to the SAME shape (one warning, quiet here).
      dead = "vct:///projects/dead-#{unique}"
      Process.put(:evogit_vct_server, :evogit_vct_absent_session_opts)

      {result, _log} =
        try do
          ExUnit.CaptureLog.with_log(fn -> SessionOpts.build(base_opts(dead)) end)
        after
          Process.put(:evogit_vct_server, stack.name)
        end

      assert result == {:error, {:invalid_session_opts, {:vct_link_unresolvable, dead}}}
    end

    test "a retired virtual_node: true opt no longer skips repo validation", %{tmp_dir: _tmp} do
      # The marker used to build a phylo-less spec over a NON-git directory. It
      # is gone: every non-`vct:` path is an ordinary repo path, so a directory
      # that is not a git repository is refused exactly like before the feature.
      plain_dir = non_git_dir!("explicit-physical")

      opts = base_opts(plain_dir, virtual_node: true, vct_point: "vct:///workspaces/demo")

      assert {:error, {:invalid_session_opts, {:not_a_git_repo, ^plain_dir, _reason}}} =
               SessionOpts.build(opts)
    end
  end

  # One isolated VCT stack with a workspace grouping ONE project-linked member.
  defp workspace_fixture!(tmp) do
    stack = start_stack(tmp)
    unique = System.unique_integer([:positive])

    member = dir!(Path.join(tmp, "member"))
    {:ok, member_link} = VCT.ensure_link("vct:///projects/member-#{unique}", member)
    {:ok, workspace} = VCT.create_workspace("team-#{unique}", [%{point: member_link.point}])
    {:ok, physical_dir} = VCT.physical_path(workspace.point)

    %{stack: stack, workspace: workspace, physical_dir: physical_dir}
  end

  # The minimal build input; every case varies only `:path` and its extras.
  defp base_opts(path, extra \\ []) do
    [agent_module: StubAgent, objective: "vct point objective", path: path] ++ extra
  end

  # A directory that is genuinely NOT inside any git repository. The ExUnit
  # `tmp_dir` lives inside this project's own checkout, and `git` resolves the
  # ENCLOSING repository from any child directory, so such a fixture has to be
  # built under the system tmp dir. The owning BEAM is part of the name
  # (`System.unique_integer/1` is unique only within one BEAM) so two concurrent
  # runs can never compute the same path, and the removal is the tolerant
  # `File.rm_rf/1`.
  defp non_git_dir!(label) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit-session-opts-#{label}-#{:os.getpid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # EXACTLY the one unresolvable shape, naming the SUPPLIED spelling.
  defp assert_unresolvable(supplied_point) do
    assert SessionOpts.build(base_opts(supplied_point)) ==
             {:error, {:invalid_session_opts, {:vct_link_unresolvable, supplied_point}}}
  end

  # One real repo: init + write + add + commit + rev-parse (the same cheap
  # fixture `session_dispatch_test.exs` uses).
  defp init_repo(root) do
    {:ok, _} = Git.init(root)
    File.write!(Path.join(root, "README.md"), "initial\n")
    {:ok, _} = Git.add(root)
    {:ok, _} = Git.commit(root, "initial")
    Git.rev_parse(root)
  end
end
