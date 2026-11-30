defmodule EvoGit.Agent.Tools.WorkspaceCommandsTest do
  @moduledoc """
  Tests for the read-only WORKSPACE command handlers
  `EvoGit.Agent.Tools.ListWorkspaces` (`ListWorkspaces.list_workspaces`) and
  `EvoGit.Agent.Tools.ShowWorkspace` (`ShowWorkspace.workspace_members`), plus
  their `EvoGit.CommandShell` registry entries.

  Each test runs against the isolated `EvoGit.Store` + `EvoGit.VCT` +
  `EvoGit.TaskRegistry` trio from `EvoGit.TaskRegistryCase`, so no app-global
  or reserved link is created, changed or forgotten; `async: true` is safe
  because the module mutates no BEAM-global state (the isolated VCT's
  `{:vct_updated, node}` broadcast reaches the app-global `EvoGit.PubSub`,
  which no concurrently running test asserts on).
  """

  use EvoGit.TaskRegistryCase, async: true

  @moduletag :tmp_dir

  alias EvoGit.Agent.Tools.ListWorkspaces
  alias EvoGit.Agent.Tools.ShowWorkspace
  alias EvoGit.CommandShell

  # A member ref that no link can resolve: the VCT stores it verbatim and
  # reports it as MISSING, which is exactly the diagnostic this test pins.
  @missing_path "/nonexistent/legacy-app"

  describe "ListWorkspaces" do
    test "lists a workspace with its point, name, ordered members, description and physical path",
         %{vct: vct} do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      assert ListWorkspaces.execute(%{}, nil, nil) ==
               "#{workspace.point} | name: Web Suite | " <>
                 "members: #{project.point}, #{@missing_path} | description: Frontend apps" <>
                 " | physical path: #{physical_path!(workspace)}"
    end

    test "renders a missing description and an empty member list as '-'", %{
      vct: vct,
      store: store,
      data_dir: data_dir
    } do
      # Creating a workspace without members is REFUSED (`:no_members`), so the
      # empty-member shape reaches the listing only as a LEGACY/seed row:
      # `EvoGit.VCT.Link.from_map/1` loads a persisted row leniently and
      # resolution then has nothing to resolve.
      assert {:error, :no_members} = EvoGit.VCT.create_workspace("Bare", [])

      :ok =
        EvoGit.Store.save_vct_links(store, [
          %{
            "point" => "vct:///workspaces/bare",
            "path" => nil,
            "name" => "Bare",
            "kind" => "workspace",
            "last_opened_at" => nil,
            "members" => [],
            "description" => nil
          }
        ])

      restart_vct!(vct, store, data_dir)

      assert ListWorkspaces.execute(%{}, nil, nil) ==
               "vct:///workspaces/bare | name: Bare | members: - | description: -" <>
                 " | physical path: #{Path.join([data_dir, "vct", "workspaces", "bare"])}"
    end

    test "renders the workspace's materialized directory below the VCT root", %{
      vct: vct,
      data_dir: data_dir
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, nil)
      forget_on_exit(workspace, vct)

      # The rendered value is EXACTLY the VCT's own answer, and that answer is
      # a REAL directory under `<data_dir>/vct/workspaces/` (the workspace's
      # materialized mirror), not a fabricated path.
      slug = EvoGit.VCT.Path.last_segment(workspace.point)
      expected = Path.join([data_dir, "vct", "workspaces", slug])

      assert {:ok, ^expected} = EvoGit.VCT.physical_path(workspace.point)
      assert File.dir?(expected)

      assert ListWorkspaces.execute(%{}, nil, nil) =~ "| physical path: #{expected}"
    end

    test "renders <unavailable> when a workspace's physical path cannot be computed", %{
      vct: vct
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      # `EvoGit.VCT.physical_path/1` is TOTAL: it answers `{:error, reason}`
      # (here `:invalid_point`, the same degradation a non-binary VCT root
      # produces) instead of raising. The listing must stay a successful
      # string with the placeholder inside it — never an error tuple. The
      # isolated instance's own state is the seam: it is per-test and dies
      # with the test's supervisor.
      unavailable_root!(vct)

      assert ListWorkspaces.execute(%{}, nil, nil) ==
               "#{workspace.point} | name: Web Suite | " <>
                 "members: #{project.point}, #{@missing_path} | description: Frontend apps" <>
                 " | physical path: <unavailable>"
    end

    test "returns No workspaces found for an empty workspace table" do
      # The isolated VCT starts with no links at all, so the listing is empty.
      assert ListWorkspaces.execute(%{}, nil, nil) == "No workspaces found."
    end
  end

  describe "ShowWorkspace" do
    test "shows the header, the resolved member and a MISSING line per unresolved ref", %{
      vct: vct
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      # A BARE name resolves too, and members stay in STORED order.
      assert ShowWorkspace.execute(%{"workspace" => "Web Suite"}, nil, nil) ==
               "#{workspace.point} | Web Suite | Frontend apps" <>
                 " | physical path: #{physical_path!(workspace)}\n" <>
                 "#{project.point} | Web App | /proj/web\n" <>
                 "MISSING: #{@missing_path}"
    end

    test "accepts the workspace point as the key", %{vct: vct, data_dir: data_dir} do
      project = link_project!("/proj/api", "API")
      workspace = create_workspace!("API Suite", project.point, nil)
      forget_on_exit(workspace, vct)

      # The header's physical path is the workspace's real materialized
      # directory under the VCT root.
      slug = EvoGit.VCT.Path.last_segment(workspace.point)
      physical = Path.join([data_dir, "vct", "workspaces", slug])
      assert {:ok, ^physical} = EvoGit.VCT.physical_path(workspace.point)
      assert File.dir?(physical)

      assert ShowWorkspace.execute(%{"workspace" => workspace.point}, nil, nil) ==
               "#{workspace.point} | API Suite | - | physical path: #{physical}\n" <>
                 "#{project.point} | API | /proj/api\n" <>
                 "MISSING: #{@missing_path}"
    end

    test "renders <unavailable> for a header whose physical path cannot be computed", %{
      vct: vct
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      # A degradation INSIDE an otherwise successful report (resolved members
      # and MISSING diagnostics still render), never an error tuple.
      unavailable_root!(vct)

      assert ShowWorkspace.execute(%{"workspace" => workspace.point}, nil, nil) ==
               "#{workspace.point} | Web Suite | Frontend apps | physical path: <unavailable>\n" <>
                 "#{project.point} | Web App | /proj/web\n" <>
                 "MISSING: #{@missing_path}"
    end

    test "rejects a non-workspace key", %{vct: vct} do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      assert {:error, message} =
               ShowWorkspace.execute(%{"workspace" => project.point}, nil, nil)

      assert message =~ "Not a workspace"
      assert message =~ project.point
      assert message =~ "not a workspace"
    end

    test "reports an unknown workspace key" do
      assert ShowWorkspace.execute(%{"workspace" => "ghost"}, nil, nil) ==
               {:error, "Workspace not found: ghost"}
    end

    test "reports an unusable key" do
      assert ShowWorkspace.execute(%{"workspace" => "/abs/path"}, nil, nil) ==
               {:error, "Invalid workspace point: /abs/path"}
    end

    test "requires a nonblank workspace argument" do
      assert ShowWorkspace.execute(%{}, nil, nil) ==
               {:error, "Missing required argument 'workspace'. Please provide a valid value."}

      assert ShowWorkspace.execute(%{"workspace" => "   "}, nil, nil) ==
               {:error, "Missing required argument 'workspace'. Please provide a valid value."}

      assert ShowWorkspace.execute(nil, nil, nil) == {:error, "Arguments must be a map/object"}
    end
  end

  describe "CommandShell dispatch" do
    test "ListWorkspaces.list_workspaces is a level-1 command returning the listing", %{
      vct: vct
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("Web Suite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      assert CommandShell.security_level("ListWorkspaces.list_workspaces") == 1

      assert CommandShell.execute("ListWorkspaces.list_workspaces") ==
               {:ok,
                "#{workspace.point} | name: Web Suite | " <>
                  "members: #{project.point}, #{@missing_path} | description: Frontend apps" <>
                  " | physical path: #{physical_path!(workspace)}"}
    end

    test "ShowWorkspace.workspace_members is level 1 and takes the workspace positional", %{
      vct: vct
    } do
      project = link_project!("/proj/web", "Web App")
      workspace = create_workspace!("WebSuite", project.point, "Frontend apps")
      forget_on_exit(workspace, vct)

      assert CommandShell.security_level("ShowWorkspace.workspace_members") == 1

      physical = physical_path!(workspace)

      # The bare display name resolves too (quoted when it contains a space).
      assert CommandShell.execute(~s|ShowWorkspace.workspace_members "WebSuite"|) ==
               {:ok,
                "#{workspace.point} | WebSuite | Frontend apps | physical path: #{physical}\n" <>
                  "#{project.point} | Web App | /proj/web\n" <>
                  "MISSING: #{@missing_path}"}

      assert CommandShell.execute("ShowWorkspace.workspace_members #{workspace.point}") ==
               {:ok,
                "#{workspace.point} | WebSuite | Frontend apps | physical path: #{physical}\n" <>
                  "#{project.point} | Web App | /proj/web\n" <>
                  "MISSING: #{@missing_path}"}
    end

    test "a second positional argument is rejected" do
      assert CommandShell.execute(~s|ShowWorkspace.workspace_members "Web Suite" "API Suite"|) ==
               {:error,
                "Too many positional arguments for 'ShowWorkspace.workspace_members': " <>
                  "expected at most 1."}
    end

    test "the handler's error tuple propagates as a shell error" do
      assert CommandShell.execute("ShowWorkspace.workspace_members ghost") ==
               {:error, "Workspace not found: ghost"}
    end
  end

  # --- Fixtures ---
  defp link_project!(path, name) do
    assert {:ok, link} = EvoGit.VCT.link(path, name: name)
    link
  end

  # ONE resolved project member (by point) plus ONE deliberately unresolvable
  # path member, so every output pins both the resolved and the missing branch.
  defp create_workspace!(name, project_point, description) do
    members = [%{"point" => project_point}, %{"path" => @missing_path}]
    opts = if description, do: [description: description], else: []

    assert {:ok, workspace} = EvoGit.VCT.create_workspace(name, members, opts)
    workspace
  end

  defp physical_path!(workspace) do
    assert {:ok, physical} = EvoGit.VCT.physical_path(workspace.point)
    physical
  end

  # Makes the isolated VCT's own root unusable, which is what makes the TOTAL
  # `EvoGit.VCT.physical_path/1` answer `{:error, :invalid_point}` for every
  # point while the link table (and therefore the listing) stays intact.
  defp unavailable_root!(vct_name) do
    pid = Process.whereis(vct_name)
    assert is_pid(pid)
    :sys.replace_state(pid, fn state -> %{state | vct_dir: nil} end)
    assert {:error, :invalid_point} = EvoGit.VCT.physical_path("vct:///workspaces/anything")
  end

  # Reboots the ISOLATED VCT (fresh pid, same store, same data dir) so it
  # re-reads the link table from SQLite exactly like a process restart. The
  # registered name is reused, so the test process' `:evogit_vct_server` seam
  # keeps pointing at the restarted instance.
  defp restart_vct!(vct_name, store_name, data_dir) do
    stop_supervised!(vct_name)

    start_supervised!(
      Supervisor.child_spec(
        {EvoGit.VCT, name: vct_name, data_dir: data_dir, store: store_name},
        id: vct_name
      ),
      restart: :temporary
    )

    :ok
  end

  # `on_exit/1` runs OUTSIDE the test process, so the isolated-instance seam has
  # to be re-installed there — without it the call would reach the APP-GLOBAL
  # `EvoGit.VCT`. The instance (and its per-test SQLite file) is normally
  # already stopped by then, so the outcome is deliberately ignored.
  defp forget_on_exit(workspace, vct_name) do
    on_exit(fn ->
      Process.put(:evogit_vct_server, vct_name)
      _ = EvoGit.VCT.forget(workspace.point)
    end)
  end
end
