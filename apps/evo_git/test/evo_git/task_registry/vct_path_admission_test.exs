defmodule EvoGit.TaskRegistry.VctPathAdmissionTest do
  @moduledoc """
  A VCT point is an EXECUTABLE LOCATION — the task-admission gate that resolves
  it (`docs/vct-links.md` §3, §6).

  A task still runs in an OS path: admission REWRITES a `vct:///…` `:path` into
  the OS path the point names and records where it came from. A WORKSPACE point
  is a WORKSPACE RUN — a WRITABLE multi-repository run whose root agent works
  ONE level above every member repository (`:workspace` / `:workspace_point`),
  never restorable; a project or reserved link point runs in the absolute OS
  path it binds. A point that names nothing is refused.

  This module pins the four layers:
    * `EvoGit.TaskRegistry.RuntimeOpts.admit_task_path/1` — the non-raising
      registry gate (absent/`nil` passes for the repo-less `:reflect` task, an
      ordinary binary passes UNCHANGED — absoluteness is still not validated,
      a non-binary is `:invalid_path`, a point is resolved or refused with
      `:vct_link_unresolvable`);
    * `EvoGit.TaskRegistry.RuntimeOpts.build_common_runtime_opts/3` — the
      raising twin for direct callers: it resolves a raw `vct:` path and carries
      `:vct_point` (plus the workspace facts) into the runtime opts;
    * the two registry call sites, `start_task/2` and `resume_task/1`, which
      refuse an unresolvable point before anything is enqueued or persisted;
    * re-admission: an already-ADMITTED point (an OS `:path`) passes through
      with its location keys intact, which is what a resumed/continued task
      needs.

  Runs `async: true`: every test gets its OWN isolated `EvoGit.Store` +
  `EvoGit.VCT` + `EvoGit.TaskRegistry` from `EvoGit.TaskRegistryCase`, and the
  registry tests never reach a spawn — the path gate runs BEFORE the config
  read, the durable-roster read and the wrapper spawn (every assertion is scoped
  to this test's own isolated store and registry). No `Process.sleep/1` is used:
  `GenServer.call` replies are the barrier.
  """
  use EvoGit.TaskRegistryCase, async: true

  alias EvoGit.TaskRegistry.RuntimeOpts
  alias EvoGit.TaskRegistry.WorkspaceFacts
  alias EvoGit.VCT.Table

  @workspace "vct:///workspaces/foo"
  @workspace_slug "foo"
  @project "vct:///projects/foo"
  @reserved "vct:///genesis-source"

  describe "the workspace-point predicate the gate relies on" do
    test "is TOTAL and PROCESS-FREE: no VCT server is needed to answer" do
      # The gate must never depend on a running `EvoGit.VCT` GenServer to
      # CLASSIFY a point (the resolution itself is the server's job), so the
      # predicate lives in the pure `EvoGit.VCT.Table` rules module: no I/O, no
      # process, no data directory. Answering here — without ever calling the
      # server — is the proof.
      assert Table.workspace_point?(@workspace)
      assert Table.workspace_point?("vct:///workspaces/foo/sub")
      # A workspace needs a NAME; a project, a reserved and a garbage point are
      # all refused as workspaces (they are handled by their own rules).
      refute Table.workspace_point?("vct:///workspaces")
      refute Table.workspace_point?(@project)
      refute Table.workspace_point?(@reserved)
      refute Table.workspace_point?("vct:garbage")
      refute Table.workspace_point?(nil)
      refute Table.workspace_point?("/tmp/ordinary/dir")
    end
  end

  describe "RuntimeOpts.admit_task_path/1 — unchanged inputs" do
    test "an ABSENT path is admitted unchanged (the repo-less :reflect task)" do
      opts = [objective: "introspect the runtime", session_mode: "oneshot"]
      assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
      assert RuntimeOpts.admit_task_path([]) == {:ok, []}
    end

    test "a NIL path is admitted unchanged" do
      opts = [path: nil, objective: "introspect"]
      assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
    end

    test "a present NON-BINARY path is refused as :invalid_path" do
      for path <- [:nowhere, 42, %{dir: "/tmp"}, ["/tmp"], {:ok, "/tmp"}] do
        assert RuntimeOpts.admit_task_path(path: path) == {:error, :invalid_path},
               "expected :invalid_path for #{inspect(path)}"
      end
    end

    test "ordinary binaries pass UNCHANGED — absoluteness and existence stay unvalidated" do
      # Out of scope on purpose: this gate only RESOLVES VCT points, so no
      # existing caller's path handling changes (a relative path is passed to the
      # runtime exactly like an absolute one).
      for path <- [
            "/tmp/test",
            "/tmp/does-not-exist-#{System.unique_integer([:positive])}",
            "relative/dir"
          ] do
        opts = [path: path, mode: "simple"]
        assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
      end
    end

    test "unrelated task opts are preserved verbatim" do
      opts = [path: "/tmp/test", mode: "simple", objective: "o", archive: true]
      assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
    end
  end

  describe "RuntimeOpts.admit_task_path/1 — a WORKSPACE point is a workspace run" do
    test "rewrites :path to the physical directory and marks the workspace facts", %{
      data_dir: data_dir
    } do
      assert {:ok, workspace} = create_workspace!(data_dir)
      assert workspace.point == @workspace

      assert {:ok, physical} = EvoGit.VCT.physical_path(@workspace)
      assert File.dir?(physical)

      opts = [path: @workspace, mode: "simple", objective: "work across the projects"]

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(opts)

      assert admitted[:path] == physical
      assert admitted[:vct_point] == @workspace
      assert admitted[:workspace_point] == @workspace
      # The STRING-keyed workspace facts ride the opts for the runtime: every
      # resolved member in stored order, the first one primary.
      assert %{"point" => @workspace, "members" => [member | _]} = admitted[:workspace]
      assert member["role"] == "primary"
      assert member["path"] == Path.join(data_dir, "member-scratch")
      # A workspace run owns one worktree PER member and no single restorable
      # run, so admission FORCES the opt off whatever the caller asked for.
      assert admitted[:persistent_state] == false
      assert {:ok, forced} = RuntimeOpts.admit_task_path(opts ++ [persistent_state: true])
      assert forced[:persistent_state] == false
      # Unrelated opts survive the rewrite.
      assert admitted[:mode] == "simple"
      assert admitted[:objective] == "work across the projects"
    end

    test "a workspace point with NO row is unresolvable, not an executable name" do
      # Only points are stored: a named-but-absent workspace and a SUB-PATH of a
      # workspace both name no row, so neither may become an execution path.
      for point <- ["vct:///workspaces/nope", "vct:///workspaces/foo/sub/dir"] do
        assert RuntimeOpts.admit_task_path(path: point) == {:error, :vct_link_unresolvable},
               "expected :vct_link_unresolvable for #{inspect(point)}"
      end
    end

    test "a workspace with NO resolved member is refused — nowhere to execute" do
      # A member ref that matches no project link resolves to `:missing`, so the
      # workspace has zero executable members even though a row exists.
      assert {:ok, _workspace} =
               EvoGit.VCT.create_workspace(@workspace_slug, [
                 %{"point" => "vct:///projects/ghost"}
               ])

      assert RuntimeOpts.admit_task_path(path: @workspace) ==
               {:error, :vct_link_unresolvable}
    end

    test "an ordinary workspace POINT opts into the workspace run even when asked" do
      # Re-admission of the OS-path form must not RE-derive workspace facts: the
      # gate only resolves points, so a plain repo path stays a plain repo path.
      opts = [path: "/tmp/ordinary-repo", workspace_point: @workspace]

      assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
    end

    test "admission never leaves a workspace point as a workspace-less :path", %{
      data_dir: data_dir
    } do
      # The gate exists to make `:path` an EXECUTABLE OS location: a workspace
      # point surviving admission names a location no runtime can enter, so
      # every spelling must come back resolved AND still marked as a run.
      assert {:ok, _workspace} = create_workspace!(data_dir)

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: @workspace, mode: "simple")

      path = Keyword.fetch!(admitted, :path)
      assert is_binary(path)
      assert path != @workspace
      assert File.dir?(path)
      assert EvoGit.Core.Workspace.run?(admitted[:workspace])
      assert WorkspaceFacts.workspace_run?(admitted)
      assert admitted[:workspace]["point"] == @workspace

      # A placeholder marker already on the opts is REPLACED by the resolved
      # facts, under either key spelling — it can never make the point a
      # workspace-less path.
      for opts <- [
            [path: @workspace, workspace: false],
            [{:path, @workspace}, {"workspace", false}],
            [path: @workspace, workspace: %{}],
            [{:path, @workspace}, {"workspace", %{}}]
          ] do
        assert {:ok, variant} = RuntimeOpts.admit_task_path(opts)

        variant_path = Keyword.fetch!(variant, :path)
        assert is_binary(variant_path)
        assert variant_path != @workspace
        assert File.dir?(variant_path)
        assert EvoGit.Core.Workspace.run?(variant[:workspace])
        assert WorkspaceFacts.workspace_run?(variant)
        assert variant[:workspace]["point"] == @workspace
      end
    end

    test ":workspace => false and %{} never become a workspace run", %{} do
      # These are the legitimate "not a workspace" markers: an ordinary
      # repository task must pass through untouched and never be forced into the
      # non-persistent workspace-run shape.
      for opts <- [
            [path: "/tmp/ordinary-repo", workspace: false],
            [path: "/tmp/ordinary-repo", workspace: %{}],
            [{:path, "/tmp/ordinary-repo"}, {"workspace", false}]
          ] do
        assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
        refute WorkspaceFacts.workspace_run?(opts)
        refute WorkspaceFacts.malformed_workspace?(opts)

        # No `:persistent_state` was asked for, so the key stays ABSENT — the
        # marker did not force the workspace run's `false`.
        assert {:ok, kept} = RuntimeOpts.admit_persistent_state(opts)
        refute Keyword.has_key?(kept, :persistent_state)
        assert kept[:persistent_state] != false

        # An explicit `true` survives as well.
        assert {:ok, forced_kept} =
                 RuntimeOpts.admit_persistent_state(opts ++ [persistent_state: true])

        assert forced_kept[:persistent_state] == true
      end
    end
  end

  describe "RuntimeOpts.admit_task_path/2 — a GENESIS task on a workspace point" do
    test "admits the PRIMARY member's OS path with NO workspace markers", %{data_dir: data_dir} do
      # A genesis task is single-repository by construction: it runs in the
      # workspace's PRIMARY member (the executor's `genesis_repo_opts!/1` is the
      # safety net), so admission must persist an ORDINARY repo row — otherwise
      # `Pause` classifies it as a non-pausable workspace run.
      assert {:ok, _workspace} = create_workspace!(data_dir)
      member_path = Path.join(data_dir, "member-scratch")

      assert {:ok, admitted} =
               RuntimeOpts.admit_task_path(
                 [path: @workspace, mode: "new", objective: "genesis on a workspace"],
                 :genesis
               )

      assert admitted[:path] == member_path
      refute Keyword.has_key?(admitted, :workspace)
      refute Keyword.has_key?(admitted, :workspace_point)
      refute Keyword.has_key?(admitted, :vct_point)
      # Normal persistent handling: NOT forced off, and an explicit `true`
      # survives so `admit_persistent_state/1` behaves like any repo task.
      refute Keyword.has_key?(admitted, :persistent_state)

      assert {:ok, explicit} =
               RuntimeOpts.admit_task_path([path: @workspace, persistent_state: true], :genesis)

      assert explicit[:persistent_state] == true
      assert explicit[:path] == member_path
      # Unrelated opts survive the rewrite.
      assert admitted[:mode] == "new"
      assert admitted[:objective] == "genesis on a workspace"
    end

    test "an explicit 'genesis' MODE is detected without the task type", %{data_dir: data_dir} do
      assert {:ok, _workspace} = create_workspace!(data_dir)
      member_path = Path.join(data_dir, "member-scratch")

      for mode <- ["genesis", :genesis] do
        assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: @workspace, mode: mode)
        assert admitted[:path] == member_path
        refute Keyword.has_key?(admitted, :workspace)
        refute Keyword.has_key?(admitted, :workspace_point)
      end

      # A garbage mode is NEVER a crash: it simply is not genesis, so the point
      # keeps today's workspace-run admission.
      assert {:ok, not_genesis} = RuntimeOpts.admit_task_path(path: @workspace, mode: :bogus)
      assert not_genesis[:workspace_point] == @workspace
      assert not_genesis[:persistent_state] == false
    end

    test "drops workspace markers an incoming opts list already carries", %{data_dir: data_dir} do
      # Defensive: a caller (or a partially decoded row) handing back the
      # workspace facts must still be admitted as an ordinary repository task.
      assert {:ok, _workspace} = create_workspace!(data_dir)
      member_path = Path.join(data_dir, "member-scratch")

      opts = [
        path: @workspace,
        workspace: workspace_map(@workspace),
        workspace_point: @workspace,
        vct_point: @workspace,
        workspace_bases: %{"alpha" => "abc123"}
      ]

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(opts, :genesis)
      assert admitted[:path] == member_path
      assert Enum.map(admitted, &elem(&1, 0)) |> Enum.sort() == [:path]
    end

    test "a workspace with NO resolvable primary member is refused", %{} do
      assert {:ok, _workspace} =
               EvoGit.VCT.create_workspace(@workspace_slug, [
                 %{"point" => "vct:///projects/ghost"}
               ])

      assert RuntimeOpts.admit_task_path([path: @workspace, mode: "new"], :genesis) ==
               {:error, :vct_link_unresolvable}
    end

    test "every non-genesis task KEEPS the writable workspace-run admission", %{
      data_dir: data_dir
    } do
      assert {:ok, _workspace} = create_workspace!(data_dir)
      assert {:ok, physical} = EvoGit.VCT.physical_path(@workspace)

      assert {:ok, admitted} =
               RuntimeOpts.admit_task_path([path: @workspace, mode: "simple"], :evolve)

      assert admitted[:path] == physical
      assert admitted[:vct_point] == @workspace
      assert admitted[:workspace_point] == @workspace
      assert %{"point" => @workspace} = admitted[:workspace]
      assert admitted[:persistent_state] == false
    end
  end

  describe "RuntimeOpts.admit_task_path/1 — a project/reserved LINK point" do
    test "rewrites :path to the link target and sets ONLY :vct_point", %{data_dir: data_dir} do
      target = Path.join(data_dir, "linked-project")
      File.mkdir_p!(target)

      assert {:ok, link} = EvoGit.VCT.link(target)
      assert link.path == target

      opts = [path: link.point, mode: "simple"]

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(opts)

      assert admitted[:path] == target
      assert admitted[:vct_point] == link.point
      # A project task is an ORDINARY repository task: no workspace facts.
      refute Keyword.has_key?(admitted, :workspace)
      refute Keyword.has_key?(admitted, :workspace_point)
      refute Keyword.has_key?(admitted, :persistent_state)
    end

    test "a RESERVED system link resolves the same way", %{data_dir: data_dir} do
      target = Path.join(data_dir, "source-checkout")
      File.mkdir_p!(target)

      assert {:ok, reserved} = EvoGit.VCT.ensure_link(@reserved, target)
      assert reserved.point == @reserved

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: @reserved)

      assert admitted[:path] == target
      assert admitted[:vct_point] == @reserved
      refute Keyword.has_key?(admitted, :workspace)
      refute Keyword.has_key?(admitted, :workspace_point)
    end

    test "a project point with NO row is unresolvable" do
      for point <- [@project, "vct:///projects/nope"] do
        assert RuntimeOpts.admit_task_path(path: point) == {:error, :vct_link_unresolvable},
               "expected :vct_link_unresolvable for #{inspect(point)}"
      end
    end
  end

  describe "RuntimeOpts.admit_task_path/1 — unparseable points" do
    test "every garbage vct: binary is refused as unresolvable" do
      for point <- ["vct:garbage", "vct:", "vct:///workspaces", "vct://other-host/projects/x"] do
        assert RuntimeOpts.admit_task_path(path: point) == {:error, :vct_link_unresolvable},
               "expected :vct_link_unresolvable for #{inspect(point)}"
      end
    end
  end

  describe "RuntimeOpts.admit_task_path/1 — re-admission" do
    test "an ADMITTED point passes through with its location keys intact" do
      # This is the shape a resumed/continued task rebuilds from its PERSISTED
      # opts: `:path` is already the OS path, so the gate must not touch it and
      # must not strip the keys admission wrote.
      opts = [
        path: "/tmp/some-workspace-view",
        vct_point: @workspace,
        workspace_point: @workspace,
        workspace: %{
          "point" => @workspace,
          "slug" => @workspace_slug,
          "name" => "foo",
          "description" => nil,
          "path" => "/tmp/some-workspace-view",
          "members" => [
            %{
              "id" => "member-scratch",
              "role" => "primary",
              "name" => "member-scratch",
              "path" => "/tmp/member-scratch",
              "point" => @project
            }
          ]
        },
        persistent_state: false,
        mode: "simple"
      ]

      assert {:ok, ^opts} = RuntimeOpts.admit_task_path(opts)
    end
  end

  describe "RuntimeOpts.build_common_runtime_opts/3 — carrying the location" do
    test "persists the workspace facts for an admitted workspace run", %{
      data_dir: data_dir
    } do
      assert {:ok, _workspace} = create_workspace!(data_dir)
      assert {:ok, physical} = EvoGit.VCT.physical_path(@workspace)

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: @workspace, mode: "simple")

      assert {nil, runtime_opts} =
               RuntimeOpts.build_common_runtime_opts(admitted, "task_1", :evolve)

      assert runtime_opts[:repo_path] == physical
      assert runtime_opts[:vct_point] == @workspace
      assert runtime_opts[:workspace_point] == @workspace
      assert runtime_opts[:workspace] == admitted[:workspace]
      assert Keyword.fetch!(runtime_opts, :persistent_state) == false
      assert runtime_opts[:task_id] == "task_1"
    end

    test "persists :vct_point only for an admitted project link", %{data_dir: data_dir} do
      target = Path.join(data_dir, "built-project")
      File.mkdir_p!(target)
      assert {:ok, link} = EvoGit.VCT.link(target)

      assert {:ok, admitted} = RuntimeOpts.admit_task_path(path: link.point, mode: "simple")

      assert {nil, runtime_opts} =
               RuntimeOpts.build_common_runtime_opts(admitted, "task_1", :evolve)

      assert runtime_opts[:repo_path] == target
      assert runtime_opts[:vct_point] == link.point
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "a DECODED (string-keyed) row still threads the location keys" do
      # `:vct_point` / `:workspace` / `:workspace_point` are atomized in
      # `EvoGit.Store.Codec`, so a decoded row arrives atom-keyed; the reader
      # still accepts the STRING spelling defensively. Losing either shape would
      # silently turn a workspace run into an ordinary single-repo task.
      opts = [
        {:path, "/tmp/some-workspace-view"},
        {"vct_point", @workspace},
        {"workspace_point", @workspace},
        {"workspace", workspace_map(@workspace)}
      ]

      assert {nil, runtime_opts} =
               RuntimeOpts.build_common_runtime_opts(opts, "task_1", :evolve)

      assert runtime_opts[:repo_path] == "/tmp/some-workspace-view"
      assert runtime_opts[:vct_point] == @workspace
      assert runtime_opts[:workspace_point] == @workspace
      assert runtime_opts[:workspace] == workspace_map(@workspace)
      assert Keyword.fetch!(runtime_opts, :persistent_state) == false
    end

    test "an ordinary path carries neither key" do
      assert {nil, runtime_opts} =
               RuntimeOpts.build_common_runtime_opts([path: "/tmp/test"], "task_1", :evolve)

      assert runtime_opts[:repo_path] == "/tmp/test"
      refute Keyword.has_key?(runtime_opts, :vct_point)
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "a RAW workspace point is resolved for a direct caller that bypassed admission", %{
      data_dir: data_dir
    } do
      assert {:ok, _workspace} = create_workspace!(data_dir)
      assert {:ok, physical} = EvoGit.VCT.physical_path(@workspace)

      assert {nil, runtime_opts} =
               RuntimeOpts.build_common_runtime_opts([path: @workspace], "task_1", :evolve)

      assert runtime_opts[:repo_path] == physical
      assert runtime_opts[:vct_point] == @workspace
      # A raw point resolution yields the location only: the workspace FACTS
      # come from admission, which a bypassing caller never ran.
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
    end

    test "a raw unresolvable point raises, naming the point" do
      error =
        assert_raise ArgumentError, fn ->
          RuntimeOpts.build_common_runtime_opts(
            [path: "vct:///workspaces/gone"],
            "task_1",
            :evolve
          )
        end

      assert error.message =~ "vct:///workspaces/gone"
      assert error.message =~ "does not resolve"
    end
  end

  describe "TaskRegistry.start_task/2" do
    test "an unresolvable point is refused, nothing is enqueued or persisted, registry stays alive",
         %{registry: registry} do
      assert TaskRegistry.start_task(:evolve,
               path: @workspace,
               mode: "simple",
               objective: "must never run"
             ) == {:error, :vct_link_unresolvable}

      assert TaskRegistry.list_tasks() == []
      assert EvoGit.Store.safe_select_all_tasks(store()) == []
      # No wrapper task was left behind, and the refusal did not take the
      # registry down with it (a raise here would have killed it).
      assert :sys.get_state(registry).task_refs == %{}
      assert Process.whereis(registry) != nil
    end

    test "a non-binary path is refused as :invalid_path", %{registry: registry} do
      assert TaskRegistry.start_task(:evolve, path: :nowhere, mode: "simple") ==
               {:error, :invalid_path}

      assert TaskRegistry.list_tasks() == []
      assert Process.whereis(registry) != nil
    end
  end

  describe "TaskRegistry.resume_task/1" do
    test "a paused row whose persisted path is an unresolvable point keeps :paused" do
      task_id = "resume_vct_#{System.unique_integer([:positive])}"
      seed_paused!(task_id, path: @workspace)

      # The path gate runs BEFORE the durable-roster gate, so a row with no
      # durable ROOT run answers the path reason — never `:not_resumable`.
      assert TaskRegistry.resume_task(task_id) == {:error, :vct_link_unresolvable}

      fetched = reload(task_id)
      assert fetched.status == :paused
      assert fetched.pause_kind == :clean
      assert fetched.finished_at == nil
      assert Keyword.get(fetched.opts, :path) == @workspace
      # Admission wrote nothing: no lease was granted to the refused resume.
      assert fetched.lease_expires_at == nil
    end
  end

  ## Helpers

  # A workspace requires at least ONE member ref (`{:error, :no_members}`
  # otherwise) and a member only RESOLVES when its repository is registered as a
  # project link — an unlinked path is `:missing` and is dropped from the
  # resolved member list, so the directory is linked FIRST.
  defp create_workspace!(data_dir) do
    member_dir = Path.join(data_dir, "member-scratch")
    File.mkdir_p!(member_dir)
    assert {:ok, link} = EvoGit.VCT.link(member_dir)

    EvoGit.VCT.create_workspace(@workspace_slug, [
      %{"path" => member_dir, "point" => link.point}
    ])
  end

  # One canonical STRING-keyed workspace map (`EvoGit.Core.Workspace.to_map/1`).
  defp workspace_map(point) do
    EvoGit.Core.Workspace.to_map(%EvoGit.Core.Workspace{
      point: point,
      slug: @workspace_slug,
      name: "foo",
      path: "/tmp/some-workspace-view",
      members: [
        %EvoGit.Core.Workspace.Member{
          id: "member-scratch",
          role: "primary",
          name: "member-scratch",
          path: "/tmp/member-scratch",
          point: @project
        }
      ]
    })
  end

  # Seeds one `:paused` row (a `:clean` pause: no `finished_at`, no lease) with
  # the given persisted opts straight into the isolated store.
  defp seed_paused!(task_id, opts) do
    task = %TaskInfo{
      id: task_id,
      type: :evolve,
      status: :paused,
      opts: opts,
      ref: nil,
      started_at: DateTime.utc_now(),
      finished_at: nil,
      logs: [],
      result: nil,
      session_mode: "oneshot",
      pause_kind: :clean,
      lease_expires_at: nil
    }

    :ok = EvoGit.Store.put_task(store(), task)
    task
  end

  defp reload(task_id), do: EvoGit.Store.get_task(store(), task_id)
end
