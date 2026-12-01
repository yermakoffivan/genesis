defmodule EvoGit.TaskControlVctPointTest do
  @moduledoc """
  "A VCT link point is usable everywhere" — pinned at the MCP TOOL layer, not
  only at the admission boundary.

  Every case goes through the real transport-independent path
  (`EvoGit.TaskControl.Tools.prepare/2` -> `EvoGit.TaskControl.start/1`,
  `list/1`, `check/1`), so the contract that matters to an assistant caller is
  the one under assertion:

  * a point survives `prepare/2` BYTE-IDENTICALLY (it is a location NAME, never
    a path to expand) while ordinary paths keep expanding (`~`, `..`);
  * a WORKSPACE point is admitted as a WRITABLE multi-repository workspace run
    (the workspace's physical directory, canonical `vct_point` +
    `workspace_point`, the STRING-keyed `workspace` facts and a FORCED
    `persistent_state: false`) and reaches `EvoGit.Runtime.Workspace`;
  * a PROJECT link point is admitted as an ORDINARY repository task at the
    link's OS target (canonical `vct_point`, no `workspace` facts);
  * a relative path is still refused at BOTH layers, an unresolvable point
    answers `vct_link_unresolvable`, `check/1` reports a point read-only,
    `resume_from` matches two spellings of one point canonically, and `list/1`
    filters by the point it was started from.

  ## Why `async: false`

  Every resolvable-point case here needs ONE link table that BOTH the caller
  and task ADMISSION can see, and they resolve it from different processes:

  * `EvoGit.VCT.server/0` is `Process.get(:evogit_vct_server) || EvoGit.VCT`;
  * `EvoGit.TaskRegistryCase` pins `:evogit_vct_server` at a per-test isolated
    VCT **in the test process only**, and its registry is a `start_supervised!/1`
    child (the ExUnit supervisor is its starter), so the pin never reaches the
    registry — admission resolves the APP-GLOBAL `EvoGit.VCT` singleton.

  `setup/1` therefore DROPS the test process' pin, so `check/1`/`prepare/2`
  (test process) and `RuntimeOpts.admit_task_path/1` (registry process) read the
  SAME instance. The forcing globals are consequently:

  * the app-global `EvoGit.VCT` singleton and its `vct_links` rows in the
    per-run app-global `tasks.sqlite`, plus the `<data_dir>/vct` tree it
    materializes (every link created here is forgotten in `on_exit`);
  * the BEAM-global `:workspace_run_fun` app-env seam (installed around the
    workspace case so no agent or LLM is ever dispatched);
  * the app-global `EvoGit.AgentScheduler`'s `model_profiles`, emptied around
    the ordinary-repository starts so their wrapper fails fast with
    `:llm_not_configured` instead of reaching a real provider (and restores the
    developer's profiles afterwards).

  Task rows themselves live in the per-test isolated store/registry, every
  started task is force-killed before the test ends, and every point slug is
  minted from a per-test-unique integer — so no row of this module is ever
  shared with another module.
  """

  use EvoGit.TaskRegistryCase, async: false

  alias EvoGit.TaskControl
  alias EvoGit.TaskControl.Tools

  @moduletag :tmp_dir

  # Generous only so a parallel-load scheduling delay cannot truncate it; the
  # awaited event is a message the wrapper sends the moment it is dispatched.
  @receive_timeout 10_000

  setup do
    # See the moduledoc: admission runs in the registry GenServer, which cannot
    # see this process' `:evogit_vct_server` pin. Dropping it makes BOTH sides
    # read the app-global `EvoGit.VCT` — one link table, one fixture.
    Process.delete(:evogit_vct_server)
    :ok
  end

  describe "a WORKSPACE point starts a writable multi-repository workspace run" do
    test "admits the canonical point, the workspace directory and persistent_state false",
         %{tmp_dir: tmp_dir} do
      slug = "ws-#{unique()}"
      member = init_repo!(Path.join(tmp_dir, slug))
      {member_link, workspace} = workspace!(slug, member)
      canonical = workspace.point

      assert {:ok, %{point: ^canonical, path: physical, workspace?: true}} =
               EvoGit.VCT.executable_location(canonical)

      assert File.dir?(physical)

      assert {:ok, prepared} =
               Tools.prepare("genesis_start_task", %{
                 "path" => canonical,
                 "objective" => "survey"
               })

      assert prepared["path"] == canonical
      # The schema default the caller sent: a workspace run must override it.
      assert prepared["persistent_state"] == true

      # The seam runs in the WRAPPER process, so it needs the test pid: a bare
      # `self()` there would report to the wrapper itself.
      test_pid = self()

      with_workspace_seam(
        fn objective, runtime_opts ->
          send(test_pid, {:workspace_run, objective, runtime_opts})
          {:ok, %{result: "seam", repos: %{}, vct: %{point: canonical, commit_sha: nil}}}
        end,
        fn ->
          assert {:ok, %{id: id, status: "running"}} = TaskControl.start(prepared)

          # The WRAPPER resolved the admitted point: this proves admission
          # handed the runtime the workspace's own directory, not the caller's
          # spelling of the point.
          assert_receive {:workspace_run, "survey", runtime_opts}, @receive_timeout
          assert runtime_opts[:repo_path] == physical
          assert runtime_opts[:vct_point] == canonical
          assert runtime_opts[:workspace_point] == canonical
          assert runtime_opts[:persistent_state] == false

          # The workspace facts ride the runtime opts STRING-keyed, exactly as a
          # persisted task opt carries them, with the LINKED member's point.
          assert %{"point" => ^canonical, "members" => [%{"point" => member_point}]} =
                   runtime_opts[:workspace]

          assert member_point == member_link.point

          task = TaskRegistry.get_task(id)
          assert task.type == :evolve
          assert task.opts[:vct_point] == canonical
          assert task.opts[:workspace_point] == canonical
          assert task.opts[:persistent_state] == false
          assert task.opts[:path] == physical
          assert task.project_path == physical
          assert %{"point" => ^canonical} = task.opts[:workspace]
          refute Keyword.has_key?(task.opts, :virtual_node)

          stop_task!(id)
        end
      )
    end
  end

  describe "session_mode on a workspace point" do
    test "prepare forwards an interactive mode and start admits it", %{tmp_dir: tmp_dir} do
      slug = "sm-#{unique()}"
      member = init_repo!(Path.join(tmp_dir, slug))
      {_member_link, workspace} = workspace!(slug, member)
      canonical = workspace.point

      assert {:ok, prepared} =
               Tools.prepare("genesis_start_task", %{
                 "path" => canonical,
                 "objective" => "chat",
                 "session_mode" => "interactive"
               })

      # The point survives byte-identically and the driver selection rides along.
      assert prepared["path"] == canonical
      assert prepared["session_mode"] == "interactive"

      # Emptying the scheduler's profiles makes the interactive session reject
      # immediately (`:llm_not_configured`) — bounded, offline, no real agent.
      without_model_profiles(fn ->
        assert {:ok, %{id: id}} = TaskControl.start(prepared)

        task = TaskRegistry.get_task(id)
        # `:session_mode` is a STRING-keyed persisted opt, so the round-tripped
        # row carries the decoded spelling.
        assert {"session_mode", "interactive"} in task.opts

        stop_task!(id)
      end)
    end

    test "an invalid mode fails ADMISSION and enqueues nothing", %{tmp_dir: tmp_dir} do
      slug = "smbad-#{unique()}"
      member = init_repo!(Path.join(tmp_dir, slug))
      {_member_link, workspace} = workspace!(slug, member)

      assert {:error, %{code: "start_failed", message: message}} =
               TaskControl.start(%{
                 "path" => workspace.point,
                 "objective" => "x",
                 "session_mode" => "bogus"
               })

      assert message =~ "invalid_session_mode"
      assert TaskRegistry.list_tasks() == []
    end
  end

  describe "a PROJECT link point starts an ordinary repository task" do
    test "admits the link's OS target and no workspace facts", %{tmp_dir: tmp_dir} do
      slug = "proj-#{unique()}"
      repo = init_repo!(Path.join(tmp_dir, slug))
      link = project_link!(slug, repo)
      point = link.point

      assert point == "vct:///projects/#{slug}"

      assert {:ok, prepared} =
               Tools.prepare("genesis_start_task", %{
                 "path" => point,
                 "objective" => "improve"
               })

      assert prepared["path"] == point

      # The wrapper's model resolution is what would touch a provider; emptying
      # the profiles makes it fail fast, so this test is bounded and offline.
      without_model_profiles(fn ->
        assert {:ok, %{id: id}} = TaskControl.start(prepared)

        task = TaskRegistry.get_task(id)
        assert task.opts[:vct_point] == point
        assert task.opts[:path] == repo
        assert task.project_path == repo
        refute Keyword.has_key?(task.opts, :virtual_node)
        refute Keyword.has_key?(task.opts, :workspace)
        refute Keyword.has_key?(task.opts, :workspace_point)

        stop_task!(id)
      end)
    end
  end

  describe "a relative path is refused at both layers" do
    test "the tool boundary and TaskControl.start/1 reject it and enqueue nothing" do
      assert {:error, message} =
               Tools.prepare("genesis_start_task", %{"path" => "./proj", "objective" => "o"})

      assert message =~ "absolute"
      assert message =~ "vct:/// link point"

      assert {:error, %{code: "invalid_arguments", message: boundary_message}} =
               TaskControl.start(%{"path" => "./proj", "objective" => "o"})

      assert boundary_message =~ "absolute"
      assert boundary_message =~ "vct:/// link point"
      assert TaskRegistry.list_tasks() == []
    end
  end

  describe "an unresolvable point" do
    test "start/1 names vct_link_unresolvable and check/1 reports it honestly", %{tmp_dir: _} do
      for point <- ["vct:///workspaces/missing-#{unique()}", "vct:garbage"] do
        assert {:error, %{code: "vct_link_unresolvable", message: message}} =
                 TaskControl.start(%{"path" => point, "objective" => "o"})

        assert message =~ point
        assert TaskRegistry.list_tasks() == []

        assert {:ok, status} = TaskControl.check(%{"path" => point})
        assert status.project.ready == false
        assert status.project.path == point
        assert status.project.vct == nil
        assert status.project.reason =~ "vct_link_unresolvable"
      end
    end
  end

  describe "Tools.prepare/2 pass-through" do
    test "a point survives byte-identically while ordinary path handling is unchanged" do
      # A NON-canonical spelling (trailing slash): the regression this pins is a
      # `Path.expand/1` that would rewrite the point into a cwd-relative path.
      spelling = "vct:///workspaces/spelled-#{unique()}/"

      for {name, args} <- [
            {"genesis_start_task", %{"path" => spelling, "objective" => "o"}},
            {"genesis_list_tasks", %{"path" => spelling}}
          ] do
        assert {:ok, prepared} = Tools.prepare(name, args)
        assert prepared["path"] == spelling
      end

      # A `~` spelling is NOT an absolute path at either layer, so it stays
      # refused instead of being silently expanded — the ordinary-path rule
      # ("absolute") is unchanged by the point pass-through.
      assert {:error, tilde_message} =
               Tools.prepare("genesis_list_tasks", %{"path" => "~/project"})

      assert tilde_message =~ "absolute"

      # An absolute path with `..` still normalizes exactly as before.
      assert {:ok, prepared} = Tools.prepare("genesis_list_tasks", %{"path" => "/tmp/a/../b"})
      assert prepared["path"] == "/tmp/b"
    end
  end

  describe "check/1 on a RESOLVABLE point" do
    test "reports the canonical point plus the OS path it executes in", %{tmp_dir: tmp_dir} do
      slug = "check-#{unique()}"
      member = init_repo!(Path.join(tmp_dir, "#{slug}-member"))
      {_member_link, workspace} = workspace!(slug, member)
      canonical = workspace.point

      assert {:ok, %{path: physical}} = EvoGit.VCT.executable_location(canonical)

      assert {:ok, status} = TaskControl.check(%{"path" => canonical})
      assert status.project.ready == true
      assert status.project.path == canonical
      assert status.project.vct == %{point: canonical, path: physical, workspace: true}
      refute Map.get(status.project, :reason)

      repo = init_repo!(Path.join(tmp_dir, "#{slug}-proj"))
      link = project_link!("#{slug}-proj", repo)

      assert {:ok, status} = TaskControl.check(%{"path" => link.point})
      assert status.project.ready == true
      assert status.project.git_action == "use_repository"
      assert status.project.path == link.point
      assert status.project.vct == %{point: link.point, path: repo, workspace: false}
      refute Map.get(status.project, :reason)
    end
  end

  describe "resume_from with a point" do
    test "a non-canonical spelling of the SAME point continues; a different point is refused",
         %{tmp_dir: tmp_dir} do
      slug = "resume-#{unique()}"
      repo = init_repo!(Path.join(tmp_dir, slug))
      link = project_link!(slug, repo)
      canonical = link.point

      previous = "previous-#{slug}"

      :ok =
        EvoGit.Store.put_task(store(), %TaskInfo{
          id: previous,
          type: :evolve,
          status: :completed,
          project_path: repo,
          opts: [path: repo, objective: "first", vct_point: canonical],
          started_at: DateTime.utc_now(),
          finished_at: DateTime.utc_now()
        })

      # Two spellings of ONE point: the pure canonicalizer and the resolver both
      # fold them, so `same_project?/2` must too.
      spelling = canonical <> "/"
      assert {:ok, ^canonical} = EvoGit.VCT.Path.canonical(spelling)
      assert {:ok, %{point: ^canonical}} = EvoGit.VCT.executable_location(spelling)

      other = project_link!("other-#{slug}", init_repo!(Path.join(tmp_dir, "other-#{slug}")))

      without_model_profiles(fn ->
        assert {:ok, prepared} =
                 Tools.prepare("genesis_start_task", %{
                   "path" => spelling,
                   "objective" => "continue",
                   "resume_from" => previous
                 })

        assert prepared["path"] == spelling
        assert {:ok, %{id: id}} = TaskControl.start(prepared)

        task = TaskRegistry.get_task(id)
        assert task.opts[:vct_point] == canonical
        assert task.opts[:resume_from] == previous
        stop_task!(id)

        count = length(TaskRegistry.list_tasks())

        assert {:error, %{code: "invalid_arguments", message: message}} =
                 TaskControl.start(%{
                   "path" => other.point,
                   "objective" => "continue",
                   "resume_from" => previous
                 })

        assert message =~ "different project"
        assert length(TaskRegistry.list_tasks()) == count
      end)
    end
  end

  describe "list/1 filtered by a WORKSPACE point" do
    test "returns the workspace's tasks through the persisted point, like a project point",
         %{tmp_dir: tmp_dir} do
      slug = "listws-#{unique()}"
      member = init_repo!(Path.join(tmp_dir, slug))
      {_member_link, workspace} = workspace!(slug, member)
      canonical = workspace.point

      assert {:ok, %{path: physical}} = EvoGit.VCT.executable_location(canonical)

      test_pid = self()

      with_workspace_seam(
        fn _objective, _runtime_opts ->
          send(test_pid, :workspace_ran)
          {:ok, %{result: "seam", repos: %{}, vct: %{point: canonical, commit_sha: nil}}}
        end,
        fn ->
          assert {:ok, %{id: id}} =
                   TaskControl.start(%{"path" => canonical, "objective" => "listed workspace"})

          # The wrapper reached the workspace seam, so the run has its admitted
          # opts and the row is persisted.
          assert_receive :workspace_ran, @receive_timeout

          # The stored row carries the canonical point in its opts (the run's
          # `project_path` is the workspace's OWN directory).
          stored = TaskRegistry.get_task(id)
          assert stored.opts[:vct_point] == canonical
          assert stored.opts[:workspace_point] == canonical
          assert stored.project_path == physical

          # A second row that names NEITHER the point nor the workspace, so the
          # point filter's match is non-vacuous.
          other_path = Path.join(tmp_dir, "elsewhere-#{slug}")
          seeded = seed!(other_path)

          # The WORKSPACE point matches the row through `opts.vct_point`, exactly
          # like a project point filter.
          assert {:ok, %{total: 1, tasks: [%{id: ^id}]}} =
                   TaskControl.list(%{"path" => canonical})

          # The admitted OS path (the workspace's physical directory) matches it
          # too — the ordinary project_path predicate.
          assert {:ok, %{total: 1, tasks: [%{id: ^id}]}} =
                   TaskControl.list(%{"path" => physical})

          # …and the unrelated row by its own path.
          assert {:ok, %{total: 1, tasks: [%{id: ^seeded}]}} =
                   TaskControl.list(%{"path" => other_path})

          assert seeded != id
          stop_task!(id)
        end
      )
    end
  end

  describe "list/1 filtered by a point" do
    test "returns exactly the task started on that point; ordinary path filters are unchanged",
         %{tmp_dir: tmp_dir} do
      slug = "list-#{unique()}"
      repo = init_repo!(Path.join(tmp_dir, slug))
      link = project_link!(slug, repo)
      canonical = link.point

      without_model_profiles(fn ->
        assert {:ok, prepared} =
                 Tools.prepare("genesis_start_task", %{
                   "path" => canonical,
                   "objective" => "listed"
                 })

        assert {:ok, %{id: id}} = TaskControl.start(prepared)

        # A second row that names NEITHER the point nor the repo, so the point
        # filter's match is non-vacuous against a two-row store.
        other_path = Path.join(tmp_dir, "elsewhere-#{slug}")
        seeded = seed!(other_path)

        assert {:ok, %{total: 1, tasks: [%{id: ^id}]}} =
                 TaskControl.list(%{"path" => canonical})

        # An ordinary path keeps today's exact `project_path` predicate: the
        # point-started task is found by its admitted OS path…
        assert {:ok, %{total: 1, tasks: [%{id: ^id}]}} =
                 TaskControl.list(%{"path" => repo})

        # …and the unrelated row by its own path.
        assert {:ok, %{total: 1, tasks: [%{id: ^seeded}]}} =
                 TaskControl.list(%{"path" => other_path})

        assert seeded != id
        stop_task!(id)
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  #
  # Every link lives in the APP-GLOBAL VCT (see the moduledoc) under a
  # per-test-unique slug, and its `on_exit` forgets it: nothing is left behind
  # in the shared `vct_links` table or the `<data_dir>/vct` tree.
  # ---------------------------------------------------------------------------

  defp unique, do: System.unique_integer([:positive])

  defp init_repo!(path) do
    File.mkdir_p!(path)
    {_, 0} = System.cmd("git", ["init", "-q", path])
    File.write!(Path.join(path, "README.md"), "seed\n")
    {_, 0} = System.cmd("git", ["-C", path, "add", "README.md"])

    {_, 0} =
      System.cmd("git", [
        "-C",
        path,
        "-c",
        "user.name=Genesis Test",
        "-c",
        "user.email=test@evogit.ai",
        "commit",
        "-q",
        "-m",
        "seed"
      ])

    path
  end

  defp project_link!(slug, path) do
    point = "vct:///projects/#{slug}"
    assert {:ok, link} = EvoGit.VCT.ensure_link(point, path)
    on_exit(fn -> EvoGit.VCT.forget(link.point) end)
    link
  end

  defp workspace!(slug, member_path) do
    member = project_link!("ws-member-#{slug}", member_path)

    assert {:ok, workspace} =
             EvoGit.VCT.create_workspace("tc-point-#{slug}", [%{point: member.point}])

    on_exit(fn -> EvoGit.VCT.forget(workspace.point) end)
    {member, workspace}
  end

  defp seed!(path) do
    id = "vct-point-control-#{unique()}"

    :ok =
      EvoGit.Store.put_task(store(), %TaskInfo{
        id: id,
        type: :evolve,
        status: :pending,
        project_path: path,
        opts: [path: path, objective: "elsewhere"],
        started_at: DateTime.utc_now()
      })

    id
  end

  # ---------------------------------------------------------------------------
  # Bounded teardown / seams
  # ---------------------------------------------------------------------------

  # Every started task is force-killed before its test ends: a real runtime
  # must never outlive the test that started it. A task that already finished
  # (the workspace case completes at once) is the expected `:not_running`.
  defp stop_task!(id) do
    case TaskRegistry.force_kill_task(id) do
      :ok -> :ok
      {:error, :not_running} -> :ok
    end
  end

  # The app-env seam read at CALL time by `EvoGit.Runtime.Workspace.run/2`, so
  # the wrapper never builds a spec, registers an agent or reaches a provider.
  defp with_workspace_seam(seam, fun) do
    original = Application.get_env(:evo_git, :workspace_run_fun)
    Application.put_env(:evo_git, :workspace_run_fun, seam)

    try do
      fun.()
    after
      if original == nil,
        do: Application.delete_env(:evo_git, :workspace_run_fun),
        else: Application.put_env(:evo_git, :workspace_run_fun, original)
    end
  end

  # An ORDINARY evolve wrapper resolves its model through the app-global
  # scheduler. Emptying `model_profiles` for the duration turns that into an
  # immediate `:llm_not_configured` failure, so these cases never make a real
  # provider call and never leave a live LLM-slot holder behind; the developer's
  # profiles are restored before the test returns.
  defp without_model_profiles(fun) do
    scheduler = Process.whereis(EvoGit.AgentScheduler)

    if scheduler do
      original = GenServer.call(scheduler, {:get_config, :model_profiles})
      :ok = EvoGit.AgentScheduler.update_config(model_profiles: [])

      try do
        fun.()
      after
        EvoGit.AgentScheduler.update_config(model_profiles: original)
      end
    else
      fun.()
    end
  end
end
