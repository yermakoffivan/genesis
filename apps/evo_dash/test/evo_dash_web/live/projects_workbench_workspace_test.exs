# Mounted workspace-as-project suite (phase-2 model, `docs/workspace-model.md`).
#
# A workspace IS the project unit: `?project=vct:///workspaces/<slug>` is the
# selection, its point is the task/session admission value and its member
# repositories are the execution scope, so the workbench renders the WORKSPACE
# overview (`data-overview-kind="workspace"`) with no OS path or Git pane,
# a point-scoped History dock and NO per-member writable / base-sha control
# (members are writable as a whole).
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

  test "the mounted workspace overview presents the workspace itself",
       %{conn: conn, workspace: workspace} do
    {:ok, view, html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    # The workspace kind renders from the selection itself; the RESOLVED roster
    # (`projects`) lands in a later frame (the async node-aware batch), so the
    # member rows are the deterministic "roster applied" witness.
    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]") and
        length(Floki.find(parse!(render(view)), "li[data-overview-member]")) == 2
    end)

    # Identity: the workspace name and point are the selection; a workspace owns
    # no OS path of its own, so no path row renders.
    assert has_element?(view, "#overview-title[data-overview-name=\"#{workspace.name}\"]")
    assert has_element?(view, "#overview-title", workspace.name)
    assert has_element?(view, "[data-overview-point]", workspace.point)
    refute has_element?(view, "[data-overview-path]")
    assert has_element?(view, "[data-overview-head]", "Managed per member repository")

    # Both members are listed, in the workspace's own order. Each row carries a
    # role badge plus the member's label and resolved OS path as child nodes (the
    # `li` itself holds no text), so the row facts are read per child.
    members =
      Floki.find(parse!(render(view)), "#workbench-project-overview li[data-overview-member]")

    assert length(members) == 2

    [first_path, second_path] = workspace.paths
    [first, second] = Enum.map(workspace.paths, &Path.basename/1)

    assert [first_row, second_row] = Enum.map(members, &member_row/1)

    assert first_row == %{role: "Primary", label: first, path: first_path}
    assert second_row == %{role: "Member", label: second, path: second_path}

    refute has_element?(view, "#overview-no-members")

    # TWO dock identities travel with the SELECTION: the workspace POINT scopes
    # History and the PRIMARY member's checkout scopes Git — a workspace owns no
    # OS path of its own, so no `vct:` value ever reaches the Git slot.
    [primary_path | _rest] = workspace.paths

    expect_dock_scope(view, workspace.point, primary_path)

    # The routed page never seeds a virtual-node Git surface, and the settled
    # page hands the shell BOTH identities so the dock offers Git and History
    # together on the overview tab too.
    refute has_element?(view, "#virtual-node-read-only-note, [data-virtual-node-point]")
    document = parse!(html)
    assert [] = Floki.find(document, "#workbench-shell #workbench-git > *")

    shell = mount_shell(conn, view)
    assert_dock_toggles(shell)
    assert has_element?(shell, "#workbench-history[data-panel-state=closed][hidden]")
    assert has_element?(shell, "#workbench-history-overlay[hidden]")
    assert has_element?(shell, "#workbench-right-resize[hidden]")

    # The page-owned Git surface resolves the PRIMARY member's checkout, so the
    # pane the dock opens is a real repository — never the workspace `vct:` point.
    wait_for(view, fn -> has_element?(view, "#workbench-git-portal") end)

    assert [scope] =
             Floki.attribute(
               parse!(render(view)),
               "#workbench-git-content",
               "data-workbench-git-scope"
             )

    refute scope =~ "vct:"
    assert scope =~ Path.basename(primary_path)

    # The scoped Assistant draft keeps the workspace identity.
    chat = "#workbench-project-overview a#overview-chat-assistant[href]"
    assert has_element?(view, chat)

    [href] =
      view
      |> element(chat)
      |> render()
      |> parse!()
      |> Floki.attribute("href")

    assert %URI{path: "/assistant", query: query} = URI.parse(href)

    assert URI.decode_query(query)["wb_project"] == workspace.point
  end

  test "the right dock keeps BOTH Git and History on every workspace tab",
       %{conn: conn, workspace: workspace} do
    [primary_path | _rest] = workspace.paths

    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    end)

    # Overview tab: the dock is scoped by the SELECTION, so both identities are
    # published and both controls render.
    expect_dock_scope(view, workspace.point, primary_path)
    assert_dock_toggles(mount_shell(conn, view))

    # New-task/compose tab: the same scope, unchanged.
    render_click(view, "compose_task")

    wait_for(view, fn -> has_element?(view, "#workbench-task-composer #task-form") end)

    expect_dock_scope(view, workspace.point, primary_path)
    assert_dock_toggles(mount_shell(conn, view))

    # Settings tab: still the same scope — a tab is a view, not an identity.
    settings = ~p"/projects/settings?#{%{project: workspace.point}}"
    render_patch(view, settings)
    assert_patch(view, settings)

    wait_for(view, fn -> has_element?(view, "#project-settings-editor") end)

    expect_dock_scope(view, workspace.point, primary_path)
    assert_dock_toggles(mount_shell(conn, view))

    # Back on the overview: the scope never drifted through the tab switches.
    overview = ~p"/projects?#{%{project: workspace.point}}"
    render_patch(view, overview)
    assert_patch(view, overview)

    wait_for(view, fn -> has_element?(view, "#workbench-project-overview") end)

    expect_dock_scope(view, workspace.point, primary_path)
    assert_dock_toggles(mount_shell(conn, view))
  end

  test "a workspace with no resolved member keeps History but offers no broken Git dock",
       %{conn: conn} do
    # A member ref that resolves to nothing (an unregistered project point) is
    # the reachable "unresolved primary" state: the workspace row exists, the
    # checkout does not.
    slug = "workbench-ws-empty-#{System.unique_integer([:positive])}"
    ghost = "vct:///projects/ghost-#{System.unique_integer([:positive])}"

    assert {:ok, entry} =
             EvoGit.VCT.create_workspace(
               "Empty workspace #{slug}",
               nil,
               [%{"point" => ghost}],
               slug: slug
             )

    point = entry.point
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point}}")

    wait_for(view, fn -> has_element?(view, "#workbench-project-overview") end)

    # No resolved primary member: the Git slot stays EMPTY (never a `vct:`
    # value), while the History/identity scope is still the workspace point.
    expect_dock_scope(view, point, "")
    assert has_element?(view, "#overview-no-members")

    shell = mount_shell(conn, view)
    assert has_element?(shell, "#workbench-history-toggle")
    refute has_element?(shell, "#workbench-git-toggle")
    assert has_element?(shell, "#workbench-git[hidden]")
    refute has_element?(shell, "#workbench-git > *")
  end

  test "the New task composer runs at workspace level with no per-member repo controls",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} =
      live(conn, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")

    # The composer renders from the selection itself, while the RESOLVED member
    # roster (`projects`) lands in a later frame (the async node-aware batch), so
    # wait for the roster's presence before reading the workspace-level form.
    wait_for(view, fn ->
      has_element?(view, "#workbench-task-composer") and
        has_element?(view, "#task-form-workspace-members")
    end)

    # The composer is the workspace-level composer: the member roster rides in
    # the task form (read-only), not in a virtual-node notice.
    assert has_element?(view, "#task-form-workspace-members")
    assert has_element?(view, "#task-options-title")
    refute has_element?(view, "#project-settings-editor, #workbench-task-settings")
    refute has_element?(view, "#workspace-details-form, #workspace-settings-dialog")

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

    # The URL keeps the workspace identity, and the tab rail names the SELECTED
    # workspace SCOPE: the workbench is keyed by the workspace POINT, so with no
    # view rendered the server-owned context title falls back to that point's
    # own basename (the workspace slug) — never the idle draft scope and never a
    # member OS path.
    assert_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")

    slug = Path.basename(workspace.point)

    shell = mount_shell(conn, view)
    assert has_element?(shell, rail_title(slug), slug)

    # The routed frame publishes the same POINT as the workbench scope.
    assert has_element?(view, "#workbench-page[data-workbench-project=\"#{workspace.point}\"]")

    # The page's draft scope still carries the workspace point.
    assert has_element?(view, "[data-task-draft-scope=\"#{workspace.point}\"]")

    # The idle surface names the SELECTION it kept (the workspace point), so it
    # reports "no window selected" — the projects hint is for an EMPTY
    # workbench. The pre-refactor layout knew no workspace project, so this
    # pair was inverted.
    assert has_element?(view, "#workbench-idle")
    assert has_element?(view, "#workbench-idle [data-workbench-idle-projects][hidden]")
    assert has_element?(view, "#workbench-idle [data-workbench-idle-window]:not([hidden])")
    refute has_element?(view, "#workbench-project-overview")
    refute has_element?(view, "#task-form")
  end

  test "settings links patch the same workbench and a rename refreshes its name, not its point",
       %{conn: conn, workspace: workspace} do
    overview = ~p"/projects?#{%{project: workspace.point}}"
    {:ok, view, _html} = live(conn, overview)
    mounted_pid = view.pid

    wait_for(view, fn ->
      has_element?(view, "#overview-title", workspace.name)
    end)

    shell = mount_shell(conn, view)
    assert has_element?(shell, rail_title(workspace.name))
    assert assigns(view).active_project_path == workspace.point

    overview_settings = "#workbench-project-overview a#overview-project-settings"

    sidebar_edit =
      ~s(#workbench-projects a.workbench-project-edit[data-workbench-project-point="#{workspace.point}"])

    sidebar_project =
      ~s(#workbench-projects a.workbench-project-link[data-workbench-project-point="#{workspace.point}"])

    assert_settings_patch(view, view, overview_settings, workspace.point)
    assert_settings_editor(view, workspace.point, workspace.name)

    # Submit through the rendered LiveComponent form; the async save must
    # refresh the selection and sidebar on this socket, not on the next mount.
    renamed = "Renamed workspace #{System.unique_integer([:positive])}"
    form = element(view, "#project-settings-editor #workspace-details-form")
    params = %{"name" => renamed, "description" => "Renamed from Project Settings"}

    render_change(form, params)
    render_submit(form, params)

    wait_for(view, fn -> match?(%{name: ^renamed}, assigns(view).active_project) end)
    assert assigns(view).active_project_path == workspace.point
    assert Process.alive?(mounted_pid)

    # Return through the routed page and verify the detached recents projection
    # separately. LiveViewTest cannot click one live root's patch link in the
    # other; the test below pins the link out of Settings independently.
    render_patch(view, overview)
    assert_patch(view, overview)

    wait_for(view, fn ->
      has_element?(view, "#overview-title", renamed) and
        has_element?(view, "[data-overview-description]", params["description"])
    end)

    renamed_shell = mount_shell(conn, view)
    assert has_element?(renamed_shell, rail_title(renamed))
    assert has_element?(renamed_shell, sidebar_project, renamed)

    assert has_element?(
             view,
             "#workbench-project-overview [data-overview-point]",
             workspace.point
           )

    refute has_element?(view, "#project-settings-editor, #workspace-details-form")
    refute has_element?(renamed_shell, rail_title(workspace.name))

    assert_settings_patch(view, renamed_shell, sidebar_edit, workspace.point)
    assert_settings_editor(view, workspace.point, renamed)
    assert Process.alive?(mounted_pid)

    # Check the saved registry row and the palette projection at the same point.
    entries = EvoDash.NodeContext.workspace_entries(node())
    assert Enum.any?(entries, &(&1.point == workspace.point and &1.name == renamed))

    render_patch(view, overview)
    assert_patch(view, overview)
    palette = render_click(view, "open_project_palette", %{})

    [row] =
      Floki.find(parse!(palette), ~s(.project-palette-item[phx-value-point="#{workspace.point}"]))

    assert Floki.text(row) =~ renamed
    refute Floki.text(row) =~ workspace.name
  end

  test "the Settings deep link opens the workspace editor and leaves no editor in New Task",
       %{conn: conn, workspace: workspace} do
    settings = "/projects/settings?" <> URI.encode_query(project: workspace.point)
    {:ok, view, _html} = live(conn, settings)
    assert_settings_editor(view, workspace.point, workspace.name)

    composer = ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}"
    render_patch(view, composer)
    assert_patch(view, composer)

    wait_for(view, fn -> has_element?(view, "#workbench-task-composer #task-form") end)
    assert has_element?(view, ~s([data-task-draft-scope="#{workspace.point}"]))
    refute has_element?(view, "#project-settings-editor, #workspace-name-input")
  end

  test "the workspace sidebar link leaves Workspace Settings by patching the same routed view",
       %{conn: conn, workspace: workspace} do
    conn = get(conn, ~p"/projects/settings?#{%{project: workspace.point}}")
    document = conn |> html_response(200) |> parse!()
    row = ~s(a.workbench-project-link[data-workbench-project-point="#{workspace.point}"])
    assert [link] = Floki.find(document, "#workbench-shell #workbench-projects #{row}")
    assert [href] = Floki.attribute(link, "href")
    assert %URI{path: "/projects", query: query, fragment: nil} = URI.parse(href)
    assert URI.decode_query(query) == %{"project" => workspace.point}

    # LiveViewTest attaches to the routed root, not the sibling shell. Exercise
    # the URL emitted by the shipped shell on that already-mounted page.
    {:ok, view, _html} = live(conn)
    assert view.module == EvoDashWeb.ProjectsLive
    assert_settings_editor(view, workspace.point, workspace.name)
    assert assigns(view).live_action == :settings

    render_patch(view, href)
    assert_patch(view, href)

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview [data-overview-point]", workspace.point)
    end)

    refute has_element?(view, "#project-settings-editor")
    assert %{live_action: :index, active_project_path: point} = assigns(view)
    assert point == workspace.point

    # A successful routed patch is not proof that clicking the sidebar link
    # would preserve the page; the shell must also advertise a patch.
    assert Floki.attribute(link, "data-phx-link") == ["patch"]
    assert Floki.attribute(link, "data-phx-link-state") == ["push"]
  end

  defp assert_settings_patch(page, owner, selector, point) do
    selector = selector <> "[data-phx-link=patch][data-phx-link-state=push]"
    assert has_element?(owner, selector)
    link = element(owner, selector)
    [href] = link |> render() |> parse!() |> Floki.attribute("href")

    assert %URI{path: "/projects/settings", query: query, fragment: nil} = URI.parse(href)
    assert URI.decode_query(query) == %{"project" => point}

    if owner == page, do: render_click(link), else: render_patch(page, href)
    assert_patch(page, href)
  end

  # The routed frame publishes the dock's TWO identities: the workspace POINT
  # (History + the tab rail's project label) and the PRIMARY member's OS
  # checkout (Git). An unresolved primary keeps the Git slot EMPTY — a `vct:`
  # value must never appear there.
  defp expect_dock_scope(view, point, git_project) do
    selector =
      ~s(#workbench-page[data-workbench-project="#{point}"][data-workbench-git-project="#{git_project}"])

    # The primary checkout comes from the loaded roster, so a freshly mounted
    # tab fills the Git slot as the async batch lands.
    wait_for(view, fn -> has_element?(view, selector) end)
    assert has_element?(view, selector)

    [published] =
      Floki.attribute(parse!(render(view)), "#workbench-page", "data-workbench-git-project")

    assert published == git_project
    refute published =~ "vct:///workspaces/"
  end

  # Both right-dock controls on one shell: the workspace selection offers Git
  # and History TOGETHER, on whichever tab is rendered.
  defp assert_dock_toggles(shell) do
    assert has_element?(
             shell,
             "#workbench-git-toggle[aria-controls=workbench-git][aria-expanded=false]"
           )

    assert has_element?(
             shell,
             "#workbench-history-toggle[aria-controls=workbench-history][aria-expanded=false]"
           )

    # The Git pane keeps its portal destination on the shell, and the diff host
    # stays behind the dock's own structure (the JS hook keys on both ids).
    assert has_element?(shell, "aside#workbench-git[hidden]")
    assert has_element?(shell, "#workbench-git-diff-host")
  end

  defp mount_shell(conn, view) do
    [token] =
      view
      |> render()
      |> parse!()
      |> Floki.attribute("#workbench-page", "data-workbench-shell-scope")

    %{socket: %{transport_pid: transport}} = :sys.get_state(view.pid, async_wait_budget_ms())

    assert {:ok, owner, _revision, scope} =
             EvoDashWeb.WorkbenchShell.Scope.verify(token, transport)

    assert owner == view.pid

    {:ok, shell, _html} =
      live_isolated(conn, EvoDashWeb.WorkbenchShell, session: %{"route_scope" => scope})

    render_async(shell, async_wait_budget_ms())
    shell
  end

  defp assert_settings_editor(view, point, name) do
    wait_for(view, fn ->
      has_element?(
        view,
        ~s|#project-settings-editor #workspace-name-input[value="#{name}"]:not([disabled])|
      )
    end)

    assert has_element?(view, ~s(#workbench-page[data-workbench-project="#{point}"]))
    assert has_element?(view, ~s(#project-settings-editor [data-workspace-point="#{point}"]))
    refute has_element?(view, "#workbench-project-overview, #workbench-task-composer")
  end

  defp rail_title(name), do: ~s(.workbench-tab-rail > .workbench-context-title[title="#{name}"])

  # Floki 0.38 only searches PARSED trees (`Floki.find/2` on a binary answers
  # `[]`), so every rendered-markup read goes through `parse!/1` first.
  defp parse!(html), do: Floki.parse_document!(html)

  # One rendered member row: the role badge, label and resolved path are CHILD
  # spans (the `li` itself holds no text).
  defp member_row(member) do
    [role, label, path] =
      member
      |> Floki.find("span")
      |> Enum.map(&(&1 |> Floki.text() |> String.trim()))

    %{role: role, label: label, path: path}
  end
end
