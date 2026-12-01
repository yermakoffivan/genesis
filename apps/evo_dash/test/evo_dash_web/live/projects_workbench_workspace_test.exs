# Mounted workspace-as-project suite (phase-2 model, `docs/workspace-model.md`).
#
# A workspace IS the project unit: `?project=vct:///workspaces/<slug>` is the
# selection, its point is the task/session admission value and its member
# repositories are the execution scope, so the workbench renders the WORKSPACE
# overview (`data-overview-kind="workspace"`) with no OS path, no Git/History
# pane of its own and NO per-member writable / base-sha control (members are
# writable as a whole).
#
# The registry is isolated per test (`EvoDash.Test.IsolatedVCT.isolate!/1`
# designates a private `EvoGit.VCT` over a private store through
# `:evogit_vct_server`, which `EvoDash.VCTScope` resolves along the mounted
# page's `$callers` chain), so the module stays `async: true` and pins only its
# own per-test-unique slugs.
defmodule EvoDashWeb.ProjectsWorkbenchWorkspaceTest.Helpers do
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.LiveViewTest

  @poll_ms 2
  @async_wait_budget_ms 30_000

  def async_wait_budget_ms, do: @async_wait_budget_ms

  # Bounded 2 ms poll over a `has_element?/3` (or any predicate) claim.
  def wait_for(view, fun, budget \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget
    do_wait_for(view, fun, deadline)
  end

  defp do_wait_for(view, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        # Flunk through the last render so the failure output shows the surface.
        assert fun.()

      true ->
        Process.sleep(@poll_ms)
        do_wait_for(view, fun, deadline)
    end
  end

  def assigns(view), do: :sys.get_state(view.pid, @async_wait_budget_ms).socket.assigns

  def make_dir!(prefix) do
    name = "#{prefix}-#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), name)
    File.mkdir_p!(dir)
    # Deadline-bounded removal: a page load may still be reading the tree.
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)
    dir
  end

  # ONE workspace over two linked member repositories, with a per-test-unique
  # slug so the point never collides with another test's fixture.
  def create_workspace! do
    slug = "workbench-ws-#{System.unique_integer([:positive])}"
    name = "Workbench Workspace #{slug}"
    first = make_dir!("evogit_wb_ws_first")
    second = make_dir!("evogit_wb_ws_second")

    points =
      Enum.map([first, second], fn path ->
        assert {:ok, link} = EvoGit.VCT.link(path)
        link.point
      end)

    assert {:ok, entry} =
             EvoGit.VCT.create_workspace(
               name,
               Enum.map(points, &%{"point" => &1}),
               slug: slug
             )

    %{
      point: Map.get(entry, :point),
      name: name,
      members: points,
      paths: [first, second]
    }
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchWorkspaceTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchWorkspaceTest.Helpers

  # The point + name are the fixtures every test mounts.
  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("evogit_workbench_ws_config")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_workbench_ws_vct")
    workspace = create_workspace!()

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), workspace: workspace}
  end

  test "the mounted workspace overview presents the workspace, never a virtual node",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    end)

    # Identity: the workspace point is the selection; a workspace owns no OS
    # path of its own, so no path row renders.
    assert has_element?(view, "#overview-title[data-overview-name=\"#{workspace.name}\"]")
    assert has_element?(view, "[data-overview-point]", workspace.point)
    refute has_element?(view, "[data-overview-path]")
    assert has_element?(view, "[data-overview-head]", "Managed per member repository")

    # Both members are listed, in the workspace's own order.
    members = Floki.find(render(view), "li[data-overview-member]")

    assert Enum.map(members, &Floki.text(&1)) |> Enum.join("\n") =~
             Path.basename(Enum.at(workspace.paths, 0))

    assert Enum.map(members, &Floki.text(&1)) |> Enum.join("\n") =~
             Path.basename(Enum.at(workspace.paths, 1))

    refute has_element?(view, "#overview-no-members")

    # A workspace run is a WRITABLE multi-repo run: no read-only virtual-node
    # machinery survives, and the page owns no Git/History pane for the point.
    refute has_element?(view, "#virtual-node-read-only-note")
    refute has_element?(view, "[data-virtual-node-point]")
    refute has_element?(view, "#workbench-git-toggle")
    refute has_element?(view, "#workbench-history-toggle")

    # The scoped Assistant draft keeps the workspace identity.
    chat = "#workbench-project-overview a#overview-chat-assistant[href]"
    assert has_element?(view, chat)
    [href] = view |> element(chat) |> render() |> Floki.attribute("href") |> then(&[&1])

    assert %URI{path: "/assistant", query: query} = URI.parse(List.first(List.wrap(href)))

    assert URI.decode_query(query)["wb_project"] == workspace.point
  end

  test "the New task composer runs at workspace level with no per-member repo controls",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} =
      live(conn, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")

    wait_for(view, fn -> has_element?(view, "#workbench-task-composer") end)

    # The composer is the workspace-level composer: the member roster rides in
    # the task form (read-only), not in a virtual-node notice.
    assert has_element?(view, "#task-form-workspace-members")
    assert has_element?(view, "#project-workspace-members")
    assert has_element?(view, "#workbench-task-settings")

    html = render(view)
    # Members are writable as a whole: no per-member writable flag or base SHA.
    refute html =~ "foreign-repo"
    refute has_element?(view, "input[name*=\"writable\"]")
    refute has_element?(view, "input[name*=\"base_sha\"]")

    # Every task mode is offered — a workspace point IS the execution target.
    assert has_element?(view, "#mode-speed-capsule")
    refute has_element?(view, "#mode-capsule-virtual-node-hint")
    refute has_element?(view, "#mode-option-genesis_new[disabled]")
    refute has_element?(view, "#mode-option-genesis_existing[disabled]")
  end

  test "wb_home=1 keeps the workspace scope while rendering no view",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    end)

    render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")

    # The URL keeps the workspace identity, and the tab rail names it.
    assert_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")

    assert has_element?(
             view,
             ".workbench-tab-rail > .workbench-context-title[title=\"#{workspace.name}\"]"
           )

    assert has_element?(view, "#workbench-idle [data-workbench-idle-window]:not([hidden])")
    refute has_element?(view, "#workbench-project-overview")
    refute has_element?(view, "#task-form")
  end
end
