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

    # Page-owned Git never portals a member checkout for a workspace. The
    # disconnected document already seeds the independent shell's closed dock.
    refute has_element?(view, "#virtual-node-read-only-note, [data-virtual-node-point]")
    refute has_element?(view, "#workbench-git-portal")
    document = parse!(html)
    assert [] = Floki.find(document, "#workbench-shell #workbench-git-toggle")

    assert [_] =
             Floki.find(
               document,
               "#workbench-shell #workbench-history-toggle[aria-expanded=false]"
             )

    assert [_] =
             Floki.find(
               document,
               "#workbench-shell #workbench-history[data-panel-state=closed][hidden]"
             )

    assert [_] = Floki.find(document, "#workbench-shell #workbench-history-overlay[hidden]")
    assert [_] = Floki.find(document, "#workbench-shell #workbench-right-resize[hidden]")

    # The routed frame publishes the workspace POINT, not an OS path.
    assert has_element?(view, "#workbench-page[data-workbench-project=\"#{workspace.point}\"]")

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

  test "the workspace sidebar link leaves Project Settings by patching the same routed view",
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
