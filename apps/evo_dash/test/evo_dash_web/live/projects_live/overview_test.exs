defmodule EvoDashWeb.ProjectsLive.OverviewTest do
  @moduledoc """
  Focused unit tests for the point-safe `EvoDashWeb.ProjectsLive.Overview.load/2`
  plus its pure point-model companions (`scope/1`, `member_options/1`,
  `workspace_slug/1`, `missing_refs/1`).

  The load contract: an OS path reads its git snapshot plus recent tasks as two
  independent `EvoDash.SafeCall.run/1` boundaries, while a WORKSPACE POINT is
  the top-level unit itself (`docs/workspace-model.md`) — it owns no git
  repository, so it reports NO git identity and reads the recent tasks recorded
  for that POINT (`project_path` IS the point for a workspace task). No
  physical-path resolution happens: `load/2` never resolves the point to a
  directory. A non-binary/blank path reads nothing.

  `load/2` runs in the CALLER process, so the `:node_context_vct_rpc` transport
  seam is installed with `Process.put/2` (never the BEAM-global app env) purely
  to PROVE it is never consulted, and a per-test-private VCT instance
  (`EvoDash.Test.IsolatedVCT`) provides the project registration
  `EvoDash.ProjectGit.snapshot/2` verifies against for the OS-path branch.

  `async: true` — every fixture is per-test-unique and the task row is written
  to the run-wide store with an exact-match `project_path` filter and deleted in
  `on_exit`.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.ProjectGit
  alias EvoDashWeb.ProjectsLive.Overview
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoGit.TaskInfo

  # The transport seam for `EvoDash.NodeContext.physical_path/2`
  # (`Process.get(:node_context_vct_rpc)` first, then app env). A workspace point
  # carries its OWN tasks, so `load/2` must NOT resolve a physical directory;
  # the tests install a recording seam and refute that it was ever consulted.
  # Delete it afterwards so it can never leak into another test on this process.
  setup do
    on_exit(fn -> Process.delete(:node_context_vct_rpc) end)
    :ok
  end

  describe "load/2 — VCT point (workspace as the top-level unit)" do
    test "a workspace point reads the tasks recorded for the POINT and reports no git identity" do
      # The `git: nil` assertion below is only meaningful if a git read on the
      # project's own repository WOULD have succeeded — so build a real
      # repository and register it (ProjectGit verifies the registration).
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

      # The seam would answer if anything resolved the point to a directory.
      Process.put(:node_context_vct_rpc, fn node, module, function, args ->
        send(self(), {:physical_path_rpc, node, module, function, args})
        {:ok, {:ok, dir}}
      end)

      # A workspace task stores its `project_path` AS THE POINT (the core never
      # substitutes a member path), so this row is reachable only by the point.
      id = seed_task!(point)

      assert %{git: git, tasks: tasks} = Overview.load(node(), point)
      assert is_nil(git)
      assert Enum.any?(tasks, &(&1.id == id))
      refute_received {:physical_path_rpc, _, _, _, _}

      # The OS-path branch for the same directory is unchanged: a git snapshot
      # plus that path's recent tasks — the point's task is NOT in it, so the
      # two branches differ exactly by their `project_path` identity.
      assert %{git: %{branch: _}, tasks: os_tasks} = Overview.load(node(), dir)
      refute Enum.any?(os_tasks, &(&1.id == id))
      refute_received {:physical_path_rpc, _, _, _, _}
    end

    test "a workspace point with no recorded tasks yields an empty payload and resolves no path" do
      # A point that names no project/workspace still reads its OWN task set:
      # there is nothing to resolve and nothing to report.
      Process.put(:node_context_vct_rpc, fn node, module, function, args ->
        send(self(), {:physical_path_rpc, node, module, function, args})
        {:error, :vct_unavailable}
      end)

      assert %{git: nil, tasks: []} = Overview.load(node(), "vct:///workspaces/unknown")
      refute_received {:physical_path_rpc, _, _, _, _}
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
    test "scope/1 describes a workspace as path-less" do
      point = "vct:///workspaces/my-slug"

      # The core's flat `t:EvoGit.VCT.workspace_entry/0` map — the ONE project
      # list the page holds.
      entry = %{
        slug: "my-slug",
        name: "W",
        description: nil,
        point: point,
        path: nil,
        members: [
          %{
            id: "a",
            role: "primary",
            name: "a",
            path: "/a",
            point: "vct:///projects/a"
          },
          # A member the registry cannot resolve: no OS path.
          %{id: "gone", role: "member", name: nil, path: nil, point: "vct:///projects/gone"}
        ],
        missing: [%{"point" => "vct:///projects/gone", "path" => nil}],
        nested: []
      }

      assigns = %{active_project_path: point, projects: [entry], current_node_name: "Local"}

      assert %{
               kind: :workspace,
               name: "W",
               path: nil,
               point: ^point,
               exec_path: ^point,
               node_label: "Local",
               available?: true,
               members: [%{path: "/a"}]
             } = Overview.scope(assigns)

      # No member path is ever the execution target.
      assert Overview.scope(assigns).exec_path == point

      assert Overview.member_options(entry) == [
               %{key: "vct:///projects/a", label: "a", path: "/a", role: "primary"}
             ]

      assert Overview.workspace_slug(point) == "my-slug"

      # `missing` and `nested` both read as stored refs, deduped.
      assert Overview.missing_refs(entry) == ["vct:///projects/gone"]
    end

    test "scope/1 still describes a raw OS path as a project" do
      path = "/tmp/overview-raw-path"

      assigns = %{
        active_project_path: path,
        active_project: %{name: "n", point: nil},
        projects: []
      }

      assert %{kind: :project, name: "n", path: ^path, exec_path: ^path, members: []} =
               Overview.scope(assigns)

      # A nil/non-map entry (the roster has not landed) is total.
      assert Overview.member_options(nil) == []
      assert Overview.missing_refs(nil) == []
    end
  end

  # `overview/1` renders the surface from ONE `page` assigns map: the resolved
  # member rows, the honest unresolved-ref rows and the neutral empty-state box
  # that carries the canonical launch refusal + the add-a-repository CTA.
  describe "overview/1 — member list and launch gating" do
    test "every member unresolved renders the missing refs AND blocks New task" do
      point = "vct:///workspaces/all-missing"

      entry = %{
        slug: "all-missing",
        name: "All Missing",
        description: nil,
        point: point,
        path: nil,
        members: [
          %{id: "gone", role: "primary", name: nil, path: nil, point: "vct:///projects/gone"}
        ],
        missing: [%{"point" => "vct:///projects/gone"}, %{"path" => "/repos/gone"}],
        nested: []
      }

      node_id = "build+east@worker"

      doc =
        overview_doc(entry, point,
          current_node_id: node_id,
          compose_task?: true,
          task_starting_commit: "release/next"
        )

      # The list is NOT hidden: both stored refs render as honest (non-error)
      # missing rows — resolved rows first, then the missing refs.
      missing_rows = Floki.find(doc, "[data-overview-missing]")
      assert length(missing_rows) == 2
      assert Floki.text(missing_rows) =~ "vct:///projects/gone"
      assert Floki.text(missing_rows) =~ "/repos/gone"
      assert Floki.find(doc, "[data-overview-member]") == []

      # The neutral empty state carries the SAME canonical sentence the launch
      # refusal flashes — "workspace", never "project".
      [box] = Floki.find(doc, "#overview-no-members")
      refusal = Workspace.launch_error_message(:no_resolved_members)
      assert Floki.text(box) =~ refusal
      assert refusal =~ "workspace"
      refute Floki.text(box) =~ "project"

      # Both entry points keep the workspace point and selected node, without
      # carrying any task composer parameters into Workspace Settings.
      params = %{"project" => point, "node" => node_id}
      assert_settings_link(doc, "#overview-project-settings", "Workspace Settings", params)

      assert_settings_link(
        doc,
        "#overview-no-members #overview-add-repository",
        "Add a repository",
        params
      )

      # New task is still disabled for this blocked project.
      assert Floki.attribute(doc, "button#overview-new-task", "disabled") == ["disabled"]
    end

    test "one resolved + one unresolved member renders both rows and keeps New task enabled" do
      point = "vct:///workspaces/mixed"

      entry = %{
        slug: "mixed",
        name: "Mixed",
        description: nil,
        point: point,
        path: nil,
        members: [
          %{
            id: "core",
            role: "primary",
            name: "Core Repo",
            path: "/repos/core",
            point: "vct:///projects/core"
          },
          %{id: "gone", role: "member", name: nil, path: nil, point: "vct:///projects/gone"}
        ],
        missing: [%{"point" => "vct:///projects/gone"}],
        nested: []
      }

      doc = entry |> overview_doc(point)

      [member_row] = Floki.find(doc, "[data-overview-member]")
      assert Floki.text(member_row) =~ "Core Repo"
      assert Floki.text(member_row) =~ "/repos/core"

      [missing_row] = Floki.find(doc, "[data-overview-missing]")
      assert Floki.text(missing_row) =~ "vct:///projects/gone"

      assert Floki.find(doc, "#overview-no-members") == []
      assert [_] = Floki.find(doc, "button#overview-new-task:not([disabled])")
    end

    test "a resolved workspace renders no empty state and keeps New task enabled" do
      point = "vct:///workspaces/resolved"

      entry = %{
        slug: "resolved",
        name: "Resolved",
        description: nil,
        point: point,
        path: nil,
        members: [
          %{
            id: "core",
            role: "primary",
            name: "Core Repo",
            path: "/repos/core",
            point: "vct:///projects/core"
          }
        ],
        missing: [],
        nested: []
      }

      doc = entry |> overview_doc(point)

      assert [_member_row] = Floki.find(doc, "[data-overview-member]")
      assert Floki.find(doc, "[data-overview-missing]") == []
      assert Floki.find(doc, "#overview-no-members") == []
      assert Floki.find(doc, "#overview-add-repository") == []
      assert [_] = Floki.find(doc, "button#overview-new-task:not([disabled])")

      assert_settings_link(doc, "#overview-project-settings", "Workspace Settings", %{
        "project" => point
      })
    end
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp assert_settings_link(doc, selector, label, params) do
    assert [{"a", _, _} = link] = Floki.find(doc, selector)
    assert String.trim(Floki.text(link)) == label
    assert Floki.attribute(link, "data-phx-link") == ["patch"]
    assert Floki.attribute(link, "phx-click") == []
    assert [href] = Floki.attribute(link, "href")
    assert %URI{path: "/projects/settings", query: query, fragment: nil} = URI.parse(href)
    assert URI.decode_query(query) == params
  end

  # Renders the overview from ONE `page` assigns map and parses the result
  # (`render_component/2` answers a binary; Floki needs a parsed document).
  defp overview_doc(entry, point, overrides \\ []) do
    page =
      Map.merge(
        %{
          active_project_path: point,
          active_project: entry,
          projects: [entry],
          current_node_name: "Local"
        },
        Map.new(overrides)
      )

    render_component(&Overview.overview/1, page: page) |> Floki.parse_document!()
  end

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

  # Inserts ONE completed task whose stored project path is `project_path` (an
  # OS path for a raw project, the VCT point for a workspace task), under a
  # per-test-unique id, through the DIRECT run-wide store (never a TaskRegistry
  # cast, which would broadcast on "tasks"). Returns the id.
  defp seed_task!(project_path) do
    id = "overview-load-task-#{System.unique_integer([:positive, :monotonic])}"

    task = %TaskInfo{
      id: id,
      type: :evolve,
      status: :completed,
      opts: [path: project_path],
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
