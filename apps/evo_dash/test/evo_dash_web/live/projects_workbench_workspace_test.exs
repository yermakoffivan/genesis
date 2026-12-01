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

  test "the mounted workspace overview presents the workspace itself",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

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

    # A workspace run is a WRITABLE multi-repo run: no read-only virtual-node
    # machinery survives, and the page owns no GIT pane for the point (a Git
    # pane needs a real checkout, and a workspace selection hands it none — no
    # member path is ever substituted). The HISTORY pane IS keyed by the
    # workspace point (the workbench is keyed by the point, not by an OS path)
    # and it renders CLOSED: the rail's toggle advertises the collapsed state
    # while the panel, its overlay and its resizer stay hidden until the client
    # opens them (open/close is JS+CSS only).
    refute has_element?(view, "#virtual-node-read-only-note")
    refute has_element?(view, "[data-virtual-node-point]")
    refute has_element?(view, "#workbench-git-toggle")

    assert has_element?(view, "#workbench-history-toggle[aria-expanded=\"false\"]")
    assert has_element?(view, "#workbench-history[data-panel-state=\"closed\"][hidden]")
    assert has_element?(view, "#workbench-history-overlay[hidden]")
    assert has_element?(view, "#workbench-right-resize[hidden]")

    # The layout publishes the workspace POINT as the workbench scope (an OS
    # path only when a real project is selected).
    assert has_element?(view, "#app-layout[data-workbench-project=\"#{workspace.point}\"]")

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

    # The URL keeps the workspace identity, and the tab rail names the SELECTED
    # workspace SCOPE: the workbench is keyed by the workspace POINT, so with no
    # view rendered the server-owned context title falls back to that point's
    # own basename (the workspace slug) — never the idle draft scope and never a
    # member OS path.
    assert_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")

    slug = Path.basename(workspace.point)

    assert has_element?(
             view,
             ".workbench-tab-rail > .workbench-context-title[title=\"#{slug}\"]",
             slug
           )

    # The layout publishes that same POINT as the workbench scope (`""` when
    # nothing is selected); the pre-refactor layout published an OS path here.
    assert has_element?(view, "#app-layout[data-workbench-project=\"#{workspace.point}\"]")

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

  test "a rename refreshes the tab title and the selection name, never the point",
       %{conn: conn, workspace: workspace} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    # The RESOLVED roster (`projects`, the async node-aware batch) is the
    # page's display-name source for both the overview rows and the tab rail,
    # so the member rows are the deterministic "roster applied" witness.
    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]") and
        length(Floki.find(parse!(render(view)), "li[data-overview-member]")) == 2
    end)

    before_path = assigns(view)[:active_project_path]
    assert before_path == workspace.point
    # The selection's IDENTITY is the point; its display label is derived from
    # the roster (`Workspace.display_name/2`), so the pre-rename name is not
    # pinned here — a deep-linked activation frame may legitimately still carry
    # the slug until a roster reload refreshes it.
    assert assigns(view)[:active_project].point == workspace.point

    assert has_element?(
             view,
             ~s(.workbench-tab-rail > .workbench-context-title[title="#{workspace.name}"])
           )

    # A name that does not contain the old one, so the row assertions below
    # cannot pass on a stale projection.
    renamed = "Renamed workspace #{System.unique_integer([:positive])}"
    refute assigns(view)[:active_project].name == renamed

    # The Project Settings disclosure carries the ONE inline
    # `EvoDashWeb.WorkspaceSettingsComponent`, and it lives in the task
    # composer, so open the composer the way the URL does (`wb_task=1`): a
    # PATCH on the SAME LiveView, never a remount.
    mounted_pid = view.pid

    render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")
    assert_patch(view, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")

    # The component keeps no editor state in the page: it loads its OWN state
    # for the point OFF-PROCESS, so the ENABLED name input is the deterministic
    # "editor loaded" witness (it renders `disabled` behind "Loading project…"
    # until the load answer lands).
    wait_for(view, fn ->
      has_element?(view, "#workspace-settings-inline #workspace-details-form") and
        has_element?(view, "#workspace-settings-inline #workspace-name-input:not([disabled])")
    end)

    # The REAL editor events (the inline component's own `phx-change` /
    # `phx-submit`, `phx-target`ed at `#workspace-settings-inline`): the submit
    # acts on the draft the change seeded, and the save runs OFF-PROCESS. On
    # success the component sends its bare `notify` (`{:workspace_settings_saved,
    # node, point}`) to this LiveView, whose handler refreshes the page chrome
    # and runs the off-process roster reload that re-derives the display name.
    form = element(view, "#workspace-settings-inline #workspace-details-form")
    params = %{"name" => renamed, "description" => "renamed from the workbench editor"}

    render_change(form, params)
    render_submit(form, params)

    # The selection NAME is refreshed the moment the save result lands (it is
    # what the composer top bar renders), not on the next activation.
    wait_for(view, fn -> assigns(view)[:active_project].name == renamed end)

    # ... and the tab rail's server-owned context title follows the reloaded
    # roster (the workspace point is the shelf's scope, never a member path).
    wait_for(view, fn ->
      has_element?(view, ~s(.workbench-tab-rail > .workbench-context-title[title="#{renamed}"]))
    end)

    refute has_element?(
             view,
             ~s(.workbench-tab-rail > .workbench-context-title[title="#{workspace.name}"])
           )

    # No remount and no page reload: the notify refreshes the SAME LiveView
    # process (a reload would re-mount the page and replace this socket).
    assert view.pid == mounted_pid

    # The slug-derived POINT (and so `active_project_path` and the draft
    # scope) is the immutable identity: byte-identical before and after.
    assert assigns(view)[:active_project_path] == before_path

    # Back on the overview surface (another PATCH on the same LiveView): the
    # rendered selection still IS this workspace, by point.
    render_patch(view, ~p"/projects?#{%{project: workspace.point}}")
    assert_patch(view, ~p"/projects?#{%{project: workspace.point}}")

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    end)

    assert has_element?(
             view,
             "#workbench-project-overview[data-overview-kind=workspace] [data-overview-point]",
             workspace.point
           )

    # The persisted registry fact: renamed, same point.
    entries = EvoDash.NodeContext.workspace_entries(node())

    assert Enum.any?(entries, fn entry ->
             Map.get(entry, :point) == workspace.point and Map.get(entry, :name) == renamed
           end)

    # The palette row is re-projected from the reloaded roster too: the new
    # display name over the SAME `phx-value-point` selection value.
    palette = render_click(view, "open_project_palette", %{})

    [row] =
      Floki.find(parse!(palette), ~s(.project-palette-item[phx-value-point="#{workspace.point}"]))

    assert Floki.text(row) =~ renamed
    refute Floki.text(row) =~ workspace.name
  end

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
