# Focused suite for the projects workbench under the WORKSPACE model
# (`docs/workspace-model.md`).
#
#   * a workspace groups one or more projects, so a selection value is `vct:///workspaces/<slug>`
#     and a workspace owns NO OS path: the routed page carries its point in
#     `data-workbench-project`, while the shell binds its Git dock to the
#     workspace's PRIMARY MEMBER checkout (never to the `vct:` point) and so
#     offers History AND Source Control, History only when no member resolves.
#   * the routed page publishes the current scope; the independent Workbench
#     shell owns the History dock and tab rail. WorkbenchClient joins the page
#     and shell for the scope-switch test; static scope checks mount the shell
#     separately. HistoryHost covers path-scoped filters and paging.
#   * task fixtures use PER-TEST-UNIQUE ids/project paths and are cleaned up
#     through a direct `EvoGit.Store.delete_task/2` (never a `TaskRegistry`
#     cast, whose `"tasks"` broadcast would arm every mounted page's debounce).
#   * the sidebar hub is cleared per test for the LOCAL `{nil, node()}` context
#     only — `EvoDashWeb.ConnCase` already does that in `setup`/`on_exit`, so it
#     is not repeated here.
#
# The suite defines its OWN fixtures instead of importing
# `EvoDashWeb.ProjectsLiveTest.Helpers`: a helper module defined in another
# `.exs` only exists once that file loads, and this file must run alone with
# `mix test apps/evo_dash/test/evo_dash_web/live/projects_workbench_test.exs`.

defmodule EvoDashWeb.ProjectsWorkbenchTest.HistoryHost do
  # Hosts the real `WorkbenchComponent` history panel for a project path, so its
  # server-side filters, searches and paging are pinned against a project scope.
  # Load-bearing position: `live_isolated/3` resolves this module at test run
  # time, so it must be defined above every case module in this file.
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok, assign(socket, project: Map.fetch!(session, "project"))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="history-surface">
      <.live_component
        module={EvoDashWeb.WorkbenchComponent}
        id="workbench-history-content"
        mode={:history}
        node_id={nil}
        target={node()}
        project={@project}
        scope_pending?={false}
      />
    </div>
    """
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchTest.Helpers do
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.LiveViewTest

  alias EvoGit.TaskInfo

  @wait_poll_ms 2
  @async_wait_budget_ms 30_000
  # `live_isolated/3` reads the endpoint from the CALLING module's attribute.
  @endpoint EvoDashWeb.Endpoint

  # The ProjectsLive mount redirects first-time users to /welcome, so isolate
  # the config dir per test (the `:config_dir_fun` seam, inherited by the
  # mounted view and its supervised load tasks through `$callers`) and mark
  # onboarding complete in it.
  def setup_workbench(%{conn: conn}) do
    tmp_dir = make_project_dir!("evogit_workbench_test")

    # `isolate!/1` registers the directory's ONLY cleanup (drain-backed, then
    # deadline-bounded removal); a second raw `File.rm_rf!/1` would run FIRST
    # (LIFO) with no drain and race a supervised page-load writer.
    EvoDash.Test.ConfigDir.isolate!("evogit_workbench_test_config")

    # A PRIVATE project registry per test: the mounted page creates/resolves
    # workspaces through `EvoDash.NodeContext` → `EvoDash.VCTScope`, which
    # resolves the instance designated by the CALLER's spawn chain (the test
    # pid), so the page and this process's own fixtures read the SAME table.
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_workbench_vct")

    EvoGit.Config.VersionState.complete_onboarding()

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), tmp_dir: tmp_dir}
  end

  def make_project_dir!(prefix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    # Deadline-bounded removal: a page load may still be reading the tree.
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)

    dir
  end

  def unique_phrase(kind) do
    "wb#{kind}#{System.unique_integer([:positive])}"
  end

  # Inserts ONE task directly into the run-wide store (no async task spawn) and
  # registers a DIRECT-store delete on exit: a `TaskRegistry` cast would
  # broadcast on "tasks" and arm every mounted page's reload debounce.
  def seed_task!(opts) do
    id = "fixture_wb_#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    task = %TaskInfo{
      id: id,
      type: :genesis,
      status: Keyword.fetch!(opts, :status),
      opts:
        [path: Keyword.fetch!(opts, :path), objective: Keyword.fetch!(opts, :objective)] ++
          Keyword.take(opts, [:vct_point]),
      ref: nil,
      started_at: now,
      finished_at: now,
      logs: [],
      result: nil
    }

    EvoGit.Store.put_task(EvoGit.Store, task)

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

  # Exercise raw-path task history independently of routed workspace scope.
  def mount_history(conn, project) do
    {:ok, view, html} =
      live_isolated(conn, EvoDashWeb.ProjectsWorkbenchTest.HistoryHost,
        session: %{"project" => project}
      )

    # The first read is issued from the component's own update, inside the
    # parent view's async queue.
    render_async(view, @async_wait_budget_ms)

    {view, html}
  end

  # A workspace groups one or more projects (`docs/workspace-model.md`): seed one workspace
  # over the given directories and return its ENTRY map, whose `:point` is the
  # page's project selection (`?project=vct:///workspaces/<slug>`). The
  # per-test unique name makes the slug — and so the point — unique too.
  def register_workspace!(paths, opts \\ []) do
    name =
      Keyword.get_lazy(opts, :name, fn -> "workspace #{System.unique_integer([:positive])}" end)

    members =
      paths
      |> List.wrap()
      |> Enum.map(fn path ->
        {:ok, link} = EvoGit.VCT.link(path, name: Path.basename(path))
        %{"path" => path, "point" => link.point}
      end)

    {:ok, entry} = EvoDash.NodeContext.create_workspace(node(), name, nil, members, [])
    on_exit(fn -> delete_workspace_quietly(entry) end)
    entry
  end

  # A workspace whose ONLY member ref is a point with no registered repository
  # link: the roster keeps the (unresolved) member, so the selection opens but
  # no OS checkout exists — no Git surface at all, History only.
  def register_unresolved_workspace!(opts \\ []) do
    name =
      Keyword.get_lazy(
        opts,
        :name,
        fn -> "unresolved workspace #{System.unique_integer([:positive])}" end
      )

    ghost = "vct:///projects/ghost-#{System.unique_integer([:positive])}"

    {:ok, entry} =
      EvoDash.NodeContext.create_workspace(node(), name, nil, [%{"point" => ghost}], [])

    on_exit(fn -> delete_workspace_quietly(entry) end)
    entry
  end

  def delete_workspace_quietly(entry) do
    # Teardown-only rescue: a cleanup failure must never mask a test failure.
    try do
      EvoDash.NodeContext.delete_workspace(node(), entry.slug)
    rescue
      _ -> :ok
    end
  end

  def workspace_overview, do: "#workbench-project-overview[data-overview-kind=workspace]"

  # The routed root and shell are siblings, so LiveViewTest only connects the
  # page. Read its signed scope and mount the real shell independently rather
  # than querying the page for chrome it cannot render.
  def mount_shell(conn, view) do
    {:ok, shell, _html} =
      live_isolated(conn, EvoDashWeb.WorkbenchShell,
        session: %{"route_scope" => route_scope(view)}
      )

    render_async(shell, @async_wait_budget_ms)
    shell
  end

  def route_scope(view) do
    [token] =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("#workbench-page", "data-workbench-shell-scope")

    %{socket: %{transport_pid: transport}} = :sys.get_state(view.pid, @async_wait_budget_ms)

    assert {:ok, owner, _revision, scope} =
             EvoDashWeb.WorkbenchShell.Scope.verify(token, transport)

    assert owner == view.pid
    scope
  end

  # A workspace with a RESOLVED primary member offers BOTH right-dock controls:
  # History is scoped to the workspace point and Git is bound to the PRIMARY
  # MEMBER's OS checkout (a `vct:` value is never handed to Git, so the routed
  # page owns the Git pane's portal). Pass `git: false` for a workspace whose
  # members never resolve: History only, no Git control at all.
  def assert_closed_workspace_history(shell, point, opts \\ []) do
    assert has_element?(shell, "#workbench-history[hidden][data-panel-state=closed]")

    assert has_element?(
             shell,
             ~s(#workbench-history[hidden] #workbench-history-project-filter option[value="#{point}"][selected])
           )

    assert has_element?(
             shell,
             "#workbench-history-toggle[aria-controls=workbench-history][aria-expanded=false]"
           )

    assert has_element?(shell, "#workbench-history-overlay[hidden]")
    assert has_element?(shell, "#workbench-right-resize[hidden]")

    if Keyword.get(opts, :git, true) do
      assert has_element?(
               shell,
               "#workbench-git-toggle[aria-controls=workbench-git][aria-expanded=false]"
             )
    else
      refute has_element?(shell, "#workbench-git-toggle")
    end

    # The shell always reserves an empty portal target; the pane itself is a
    # portal owned by the routed page.
    assert has_element?(shell, "aside#workbench-git[hidden]")
    refute has_element?(shell, "#workbench-git > *")
  end

  # A workspace's POINT is page metadata; the closed History dock is checked
  # on the shell, not by inspecting the routed LiveView for absent chrome.
  # The routed page keeps owning the Git pane's portal for a RESOLVED primary
  # member (`git: false` pins a workspace whose members never resolve), so the
  # portal is the ONE surviving body element beside the idle marker.
  def assert_empty_workspace_view(view, point, opts \\ []) do
    assert has_element?(view, ~s(#workbench-page[data-workbench-project="#{point}"]))

    assert has_element?(
             view,
             ~s(#dashboard-root[data-workbench-compose=false][data-project="#{point}"])
           )

    assert has_element?(view, "#workbench-idle")

    if Keyword.get(opts, :git, true) do
      assert has_element?(view, "#workbench-git-portal")
    else
      refute has_element?(view, "#workbench-git-portal")
    end

    refute has_element?(view, "#workbench-project-overview, #task-form")
    refute has_element?(view, "#dashboard-root[phx-hook=StatePersistence]")
    assert_no_default_draft(view)
  end

  def assert_no_default_draft(view) do
    refute has_element?(view, "#workbench-page[data-workbench-default-draft]")
  end

  # The resolved display name is carried in the signed scope. Empty-tab URLs
  # deliberately leave it unset and the shell falls back to the point's slug.
  def wait_for_route_name(view, name) do
    wait_for(view, fn -> route_scope(view).workbench_context_name == name end)
  end

  def row_selector(id), do: "#workbench-history-rows [data-workbench-item][data-item-id='#{id}']"

  # Bounded poll on the RENDERED output: the assertion is the RENDER, not an
  # internal assign, so this catches exactly what a user would see. 2 ms
  # cadence, `@async_wait_budget_ms` deadline, never a fixed sleep as a
  # mechanism.
  def wait_for(view, predicate) when is_function(predicate, 0) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms

    poll = fn poll ->
      cond do
        predicate.() ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk(
            "timed out waiting for the workbench history render; last panel render:\n" <>
              history_panel_html(view)
          )

        true ->
          Process.sleep(@wait_poll_ms)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  defp history_panel_html(view) do
    document = view |> render() |> Floki.parse_document!()

    case Floki.find(document, "#workbench-history-content") do
      [] -> "(no #workbench-history-content in the render)"
      nodes -> Floki.raw_html(nodes)
    end
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchTest.Helpers

  alias EvoDashWeb.WorkbenchTestClient, as: WorkbenchClient

  setup context do
    setup_workbench(context)
  end

  defp default_draft(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#workbench-page", "data-workbench-default-draft")
    |> List.first()
  end

  describe "project empty-tabs route" do
    test "switching workspaces on wb_home updates History on the already-bound shell", %{
      conn: conn,
      tmp_dir: first
    } do
      second = make_project_dir!("evogit_workbench_second")

      [{first_point, first_task}, {second_point, second_task}] =
        for path <- [first, second] do
          workspace = register_workspace!(path)

          task =
            seed_task!(
              path: path,
              vct_point: workspace.point,
              objective: unique_phrase("workspace"),
              status: :failed
            )

          {workspace.point, task}
        end

      # Sharing a checkout path does not put a task in workspace History.
      seed_task!(path: second, objective: unique_phrase("checkout"), status: :failed)

      first_path = ~p"/projects?#{%{project: first_point, wb_home: "1"}}"
      second_path = ~p"/projects?#{%{project: second_point, wb_home: "1"}}"
      {page, shell} = WorkbenchClient.mount(conn, first_path)
      assert_mounted_history(page, shell, first_point, first_task)

      # Patch the routed page and bind its new token on the same shell, as the
      # browser does. Returning to the first scope must load its rows again.
      for {path, point, task} <- [
            {second_path, second_point, second_task},
            {first_path, first_point, first_task}
          ] do
        WorkbenchClient.request(page, "live_patch", %{"url" => @endpoint.url() <> path})
        assert_mounted_history(page, shell, point, task)
      end
    end

    test "a workspace point keeps the workspace scope and renders its overview", %{
      conn: conn,
      tmp_dir: path
    } do
      workspace = register_workspace!(path)
      seed_task!(path: path, objective: unique_phrase("workspace"), status: :completed)
      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

      wait_for(view, fn ->
        has_element?(view, workspace_overview() <> " [data-overview-point]", workspace.point)
      end)

      # The workspace IS the project: its POINT is the identity row AND the
      # shell's project scope, and it owns no OS path of its own — so no Path
      # row renders and the Git pane is bound to the PRIMARY MEMBER's checkout,
      # which the routed page renders as its portal. The history panel is
      # mounted keyed by the point but CLOSED, so its filters are present yet
      # unreachable.
      refute has_element?(view, workspace_overview() <> " [data-overview-path]")

      assert has_element?(
               view,
               ~s(#dashboard-root[data-workbench-compose=false][data-project="#{workspace.point}"])
             )

      assert has_element?(view, ~s(#workbench-page[data-workbench-project="#{workspace.point}"]))
      wait_for(view, fn -> has_element?(view, "#workbench-git-portal") end)

      wait_for_route_name(view, workspace.name)
      shell = mount_shell(conn, view)
      assert_closed_workspace_history(shell, workspace.point)
      assert has_element?(shell, ".workbench-tab-rail > .workbench-context-title", workspace.name)
      # The workspace advertises its OWN point as the scoped draft project.
      draft = default_draft(view)
      assert draft =~ "/assistant?"
      assert URI.decode_query(URI.parse(draft).query)["wb_project"] == workspace.point

      # Closing the last tab keeps the same workspace scope with no view.
      render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")
      assert_empty_workspace_view(view, workspace.point)
      assert route_scope(view).workbench_project == workspace.point
    end
  end

  describe "right workbench panels" do
    test "the history panel renders closed and does not repeat the workspace name", %{
      conn: conn,
      tmp_dir: path
    } do
      workspace = register_workspace!(path, name: unique_phrase("panel"))
      {:ok, view, html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

      wait_for(view, fn ->
        has_element?(view, workspace_overview() <> " [data-overview-point]", workspace.point)
      end)

      # The independent shell is already closed in the disconnected document.
      document = Floki.parse_document!(html)

      assert [_] =
               Floki.find(
                 document,
                 "#workbench-shell aside.workbench-history#workbench-history[hidden][data-panel-state=closed]"
               )

      assert [] = Floki.find(document, "#workbench-page #workbench-history")

      # The connected shell loads its own filters for the current route scope.
      # Wait for the PRIMARY member's checkout to resolve first: the page's
      # signed scope carries that Git project, so a shell bound before the
      # roster lands could never render the Git control.
      wait_for(view, fn -> has_element?(view, "#workbench-git-portal") end)
      shell = mount_shell(conn, view)
      assert_closed_workspace_history(shell, workspace.point)
      # With a resolved primary member the routed page renders the Git pane's
      # portal next to the closed History dock.
      assert has_element?(view, "#workbench-git-portal")

      # The panel's OWN heading/scope chrome does not repeat the workspace name.
      # The one place the name appears is the workspace filter's OPTION — the
      # workspace is offered as a filter choice, not echoed as a panel title.
      panel = shell |> element("#workbench-history") |> render() |> Floki.parse_fragment!()

      chrome =
        Floki.find(
          panel,
          ".workbench-section-heading, .workbench-hint, .workbench-history-field-label"
        )

      refute Floki.text(chrome) =~ workspace.name

      assert [_workspace_option] =
               panel
               |> Floki.find("#workbench-history-project-filter option")
               |> Enum.filter(&(Floki.text(&1) |> String.trim() == workspace.name))
    end

    test "a workspace whose member ref never resolves keeps History and offers no Git", %{
      conn: conn
    } do
      workspace = register_unresolved_workspace!()
      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

      wait_for(view, fn ->
        has_element?(view, ~s(#workbench-page[data-workbench-project="#{workspace.point}"]))
      end)

      # No member resolves to a checkout, so the Git pane has nothing to show.
      refute has_element?(view, "#workbench-git-portal")
      shell = mount_shell(conn, view)
      assert_closed_workspace_history(shell, workspace.point, git: false)
    end
  end

  describe "history filters" do
    test "one server-side form places the workspace and status filters before search",
         %{conn: conn, tmp_dir: tmp_dir} do
      {view, _html} = mount_history(conn, tmp_dir)

      assert has_element?(
               view,
               "#workbench-history-filters[phx-change=history_filters][phx-submit=history_filters]"
             )

      # The search box is a REAL server-rendered input, always visible: the old
      # collapsed toggle (`#workbench-history-search-toggle`) and the hidden
      # query wrapper no longer exist.
      assert has_element?(view, "#workbench-history-search[name=query][phx-debounce='300']")
      refute has_element?(view, "#workbench-history-search[hidden]")
      refute has_element?(view, "#workbench-history-query[hidden]")
      refute has_element?(view, "#workbench-history-search-toggle")

      # The workspace filter offers "All workspaces" first and DEFAULTS to the
      # workspace being viewed.
      project_select = view |> element("#workbench-history-project-filter") |> render()
      [first_option | _] = select_options(project_select)
      assert Floki.attribute([first_option], "value") == [""]
      assert Floki.text(first_option) == "All workspaces"
      assert selected_option_values(project_select) == [tmp_dir]

      project_name = Path.basename(tmp_dir)

      assert has_element?(
               view,
               "#workbench-history-project-filter option[selected]",
               project_name
             )

      # The status filter offers "Any status" first, then the full inventory.
      status_select = view |> element("#workbench-history-status-filter") |> render()

      assert status_select |> select_options() |> Floki.attribute("value") ==
               [
                 ""
                 | ~w(pending running finalizing awaiting_input cancelling pausing paused completed failed cancelled)
               ]

      # No status is preselected beyond the leading `""` option, which the
      # browser selects by default (`history_status` starts empty).
      assert selected_option_values(status_select) == []

      # Both selects keep their accessible labels and precede search in DOM order.
      form = view |> element("#workbench-history-filters") |> render() |> Floki.parse_fragment!()

      assert [_, _, "workbench-history-search"] =
               Floki.attribute(
                 form,
                 "#workbench-history-project-filter, #workbench-history-status-filter, #workbench-history-search",
                 "id"
               )

      assert has_element?(
               view,
               "label.workbench-history-field[for='workbench-history-project-filter']",
               "Workspace"
             )

      assert has_element?(
               view,
               "label.workbench-history-field[for='workbench-history-status-filter']",
               "Status"
             )

      assert has_element?(view, "#workbench-history-project-filter.workbench-history-filter")
      assert has_element?(view, "#workbench-history-status-filter.workbench-history-filter")
    end

    test "selecting All workspaces widens the scope server-side", %{conn: conn, tmp_dir: tmp_dir} do
      other_dir = make_project_dir!("evogit_workbench_other")
      prefix = unique_phrase("widen")

      current_id = seed_task!(path: tmp_dir, objective: "#{prefix} current", status: :completed)
      other_id = seed_task!(path: other_dir, objective: "#{prefix} other", status: :completed)

      {view, _html} = mount_history(conn, tmp_dir)

      # Default scope = the workspace being viewed.
      wait_for(view, fn -> has_element?(view, row_selector(current_id)) end)
      refute has_element?(view, row_selector(other_id))

      assert has_element?(
               view,
               "#workbench-history-project-filter option[selected]",
               Path.basename(tmp_dir)
             )

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"project" => "", "query" => prefix})

      wait_for(view, fn ->
        has_element?(view, row_selector(current_id)) and
          has_element?(view, row_selector(other_id))
      end)

      assert has_element?(
               view,
               "#workbench-history-project-filter option[value='']",
               "All workspaces"
             )

      refute has_element?(
               view,
               "#workbench-history-project-filter option[selected]:not([value=''])"
             )
    end

    test "the search box filters server-side", %{conn: conn, tmp_dir: tmp_dir} do
      prefix = unique_phrase("search")
      alpha_id = seed_task!(path: tmp_dir, objective: "#{prefix} alpha", status: :completed)
      beta_id = seed_task!(path: tmp_dir, objective: "#{prefix} beta", status: :completed)

      {view, _html} = mount_history(conn, tmp_dir)

      wait_for(view, fn ->
        has_element?(view, row_selector(alpha_id)) and has_element?(view, row_selector(beta_id))
      end)

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => "#{prefix} alpha"})

      wait_for(view, fn ->
        has_element?(view, row_selector(alpha_id)) and
          not has_element?(view, row_selector(beta_id))
      end)

      # Clearing the query brings the widened set back.
      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => ""})

      wait_for(view, fn ->
        has_element?(view, row_selector(alpha_id)) and has_element?(view, row_selector(beta_id))
      end)
    end

    test "the status filter narrows server-side", %{conn: conn, tmp_dir: tmp_dir} do
      completed_id =
        seed_task!(path: tmp_dir, objective: unique_phrase("done"), status: :completed)

      failed_id = seed_task!(path: tmp_dir, objective: unique_phrase("broke"), status: :failed)

      {view, _html} = mount_history(conn, tmp_dir)

      wait_for(view, fn ->
        has_element?(view, row_selector(completed_id)) and
          has_element?(view, row_selector(failed_id))
      end)

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"status" => "failed"})

      wait_for(view, fn ->
        has_element?(view, row_selector(failed_id)) and
          not has_element?(view, row_selector(completed_id))
      end)
    end

    test "the segmented switch updates both pressed states and the displayed kind", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      task_id = seed_task!(path: tmp_dir, objective: unique_phrase("kind"), status: :completed)

      {view, _html} = mount_history(conn, tmp_dir)

      wait_for(view, fn -> has_element?(view, row_selector(task_id)) end)
      assert_history_kind(view, "task")

      view
      |> element(".workbench-history-switch button", "Conversations")
      |> render_click()

      assert_history_kind(view, "chat")

      # ChatHistory is shared with exact-content readers in async suites. Use a
      # no-match query to exercise the empty state without writing to the cache.
      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => unique_phrase("no-chat")})

      wait_for(view, fn ->
        has_element?(view, "#workbench-history-content[data-workbench-history-empty=true]") and
          history_row_ids(view) == []
      end)

      assert has_element?(view, "#workbench-history-content", "No conversations found.")

      view
      |> element(".workbench-history-switch button", "Tasks")
      |> render_click()

      assert_history_kind(view, "task")

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => ""})

      wait_for(view, fn -> history_row_ids(view) == [task_id] end)
      refute has_element?(view, "#workbench-history-content", "No conversations found.")
    end
  end

  describe "history rows" do
    test "a task row carries the documented item hooks", %{conn: conn, tmp_dir: tmp_dir} do
      objective = unique_phrase("row")
      id = seed_task!(path: tmp_dir, objective: objective, status: :completed)

      {view, _html} = mount_history(conn, tmp_dir)
      wait_for(view, fn -> has_element?(view, row_selector(id)) end)

      assert has_element?(view, "#{row_selector(id)}[data-workbench-item='task']")
      refute has_element?(view, "#{row_selector(id)} [class*='hero-clipboard']")

      # A FINISHED run opens its review page: that is where its output (diff,
      # merge/reject, archive) lives.
      assert has_element?(
               view,
               "#{row_selector(id)}[data-item-title='#{objective}'][data-item-href='/review/#{id}']"
             )

      assert has_element?(view, "#{row_selector(id)}[data-item-state='Completed']")

      assert has_element?(
               view,
               "#{row_selector(id)} a[data-workbench-open][href='/review/#{id}']"
             )

      # A COMPLETED row is not "active" — the attribute is only rendered for the
      # in-flight states, so its absence is the contract here.
      refute has_element?(view, "#{row_selector(id)}[data-item-active]")

      # "Load more tasks" only exists past the first 15-row page.
      refute has_element?(view, "#workbench-history-rows [data-workbench-more]")
    end

    test "the destination follows the lifecycle state", %{conn: conn, tmp_dir: tmp_dir} do
      prefix = unique_phrase("dest")

      # Finished runs are reviewable: their row belongs on the review page.
      finished =
        for status <- [:completed, :failed, :cancelled] do
          {status, seed_task!(path: tmp_dir, objective: "#{prefix} #{status}", status: status)}
        end

      # Live runs are focused on the tasks page instead.
      live_statuses = [
        :pending,
        :running,
        :finalizing,
        :cancelling,
        :awaiting_input,
        :pausing,
        :paused
      ]

      live =
        for status <- live_statuses do
          {status, seed_task!(path: tmp_dir, objective: "#{prefix} #{status}", status: status)}
        end

      {view, _html} = mount_history(conn, tmp_dir)

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => prefix})

      wait_for(view, fn -> length(history_row_ids(view)) == length(finished) + length(live) end)

      for {status, id} <- finished do
        row = row_selector(id)
        href = "/review/#{id}"

        assert has_element?(view, "#{row}[data-item-href='#{href}']"),
               "expected the #{status} row to open #{href}"

        assert has_element?(view, "#{row} a[data-workbench-open][href='#{href}']")

        # Finished means finished: never marked active, never routed at /tasks.
        refute has_element?(view, "#{row}[data-item-active]")
        refute has_element?(view, "#{row}[data-item-href^='/tasks']")
      end

      for {status, id} <- live do
        # `?task=<id>` IS the tasks page's focus mode (it filters the page to the
        # one task and opens its card), so a live row lands on that run.
        row = row_selector(id)
        href = "/tasks?task=#{id}"

        assert has_element?(view, "#{row}[data-item-href='#{href}']"),
               "expected the #{status} row to focus its run on /tasks"

        assert has_element?(view, "#{row} a[data-workbench-open][href='#{href}']")
        refute has_element?(view, "#{row}[data-item-href^='/review/']")
        # The in-flight statuses are the ones the presentational flag marks.
        assert has_element?(view, "#{row}[data-item-active='true']")
      end
    end

    test "both destinations keep the viewed node, joined correctly" do
      alias EvoDashWeb.WorkbenchComponent

      # The row hrefs are built by `navigation_path/3`, which puts `node:` FIRST
      # and `&`-joins any further param — the `with_node_param/2` gotcha, where a
      # second `?` would corrupt the query.
      assert WorkbenchComponent.navigation_path("/review/abc", "remote-7") ==
               "/review/abc?node=remote-7"

      assert WorkbenchComponent.navigation_path("/tasks", "remote-7", task: "abc") ==
               "/tasks?node=remote-7&task=abc"

      assert WorkbenchComponent.navigation_path("/review/abc", nil) == "/review/abc"
      assert WorkbenchComponent.navigation_path("/tasks", nil, task: "abc") == "/tasks?task=abc"
    end

    test "the first page holds 15 rows and Load more appends the rest", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      prefix = unique_phrase("page")

      ids =
        for index <- 1..17 do
          seed_task!(path: tmp_dir, objective: "#{prefix} #{index}", status: :completed)
        end

      {view, _html} = mount_history(conn, tmp_dir)

      view
      |> element("#workbench-history-filters")
      |> render_change(%{"query" => prefix})

      # The first page has 15 entries; Load more retains them and appends the rest.
      more = "#workbench-history-rows [data-workbench-more]"
      wait_for(view, fn -> length(history_row_ids(view)) == 15 and has_element?(view, more) end)
      first_page = history_row_ids(view)

      view |> element(more) |> render_click()

      wait_for(view, fn ->
        length(history_row_ids(view)) == 17 and not has_element?(view, more)
      end)

      all_rows = history_row_ids(view)
      assert Enum.take(all_rows, 15) == first_page
      assert Enum.sort(all_rows) == Enum.sort(ids)
    end
  end

  # -- fixtures -------------------------------------------------------------

  defp assert_history_kind(view, kind) do
    indicator = Map.fetch!(%{"task" => "tasks", "chat" => "conversations"}, kind)
    switch = ".workbench-history-switch[data-history-kind='#{indicator}']"

    assert has_element?(
             view,
             "#{switch} button[data-workbench-kind=task][aria-pressed='#{kind == "task"}']",
             "Tasks"
           )

    assert has_element?(
             view,
             "#{switch} button[data-workbench-kind=chat][aria-pressed='#{kind == "chat"}']",
             "Conversations"
           )
  end

  defp assert_mounted_history(page, shell, point, task_id) do
    WorkbenchClient.bind_shell(page, shell)

    selected = ~s(#workbench-history-project-filter option[value="#{point}"][selected])

    html =
      WorkbenchClient.await_html(shell, "History scope #{point} with task #{task_id}", fn html ->
        document = Floki.parse_fragment!(html)
        Floki.find(document, selected) != [] and Floki.find(document, row_selector(task_id)) != []
      end)

    document = Floki.parse_fragment!(html)
    assert history_row_ids(document) == [task_id]
    assert [_] = Floki.find(document, "#workbench-history[hidden][data-panel-state=closed]")
  end

  defp history_row_ids(document) when is_list(document) do
    document
    |> Floki.find("#workbench-history-rows [data-workbench-item][data-item-id]")
    |> Floki.attribute("data-item-id")
  end

  defp history_row_ids(view), do: view |> render() |> Floki.parse_document!() |> history_row_ids()

  # Floki's document parser drops `<option>` children of a fragment-level
  # `<select>`, so the rendered select is parsed as a FRAGMENT first.
  defp select_options(select_html) do
    select_html
    |> Floki.parse_fragment!()
    |> Floki.find("option")
  end

  defp selected_option_values(select_html) do
    select_html
    |> Floki.parse_fragment!()
    |> Floki.find("option[selected]")
    |> Floki.attribute("value")
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchConversationTest do
  # Seeding EvoDash.ChatHistory would race the async suite's exact cache reads.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchTest.Helpers

  setup context do
    setup_workbench(context)
  end

  test "a conversation row in project history opens its Assistant session", %{
    conn: conn,
    tmp_dir: path
  } do
    chat_id = System.unique_integer([:positive])
    title = unique_phrase("chat")
    on_exit(fn -> EvoDash.ChatHistory.delete_chat(chat_id) end)

    :ok =
      EvoDash.ChatHistory.put_state(chat_id, %{
        transcript: [%{role: :user, text: title}],
        workspace: %{path: path, node: node(), node_id: nil}
      })

    {view, _html} = mount_history(conn, path)
    view |> element(".workbench-history-switch button", "Conversations") |> render_click()

    row = "#{row_selector(chat_id)}[data-workbench-item='chat']"
    href = "/assistant?session=#{chat_id}"

    wait_for(view, fn -> has_element?(view, row) end)
    assert has_element?(view, "#{row}[data-item-href='#{href}']")
    assert has_element?(view, "#{row} a[data-workbench-open][href='#{href}']", title)
  end
end

# This fixture is local to the VCT case; the unique target IDs are saved in
# the test's isolated config directory, and events go only to its view.
defmodule EvoDashWeb.ProjectsWorkbenchVctTest.ConnectionManager do
  use GenServer

  def start_link(id), do: GenServer.start_link(__MODULE__, id)

  @impl true
  def init(id) do
    {:ok, _} = Registry.register(EvoGit.RemoteConnection.Registry, id, :status)
    {:ok, %{phase: :connecting, node: nil, last_error: nil}}
  end

  @impl true
  def handle_call(:status, _from, status), do: {:reply, status, status}
  def handle_call({:set_status, status}, _from, _previous), do: {:reply, :ok, status}
end

defmodule EvoDashWeb.ProjectsWorkbenchVctTest do
  # Sync because these cases drive WHOLE-PAGE palette navigation through the
  # process-global `EvoDash.ActiveTasks` hub and register fake remote targets in
  # the shared `EvoGit.RemoteConnection.Registry`; the project registry itself
  # is isolated per test (`EvoDash.Test.IsolatedVCT.isolate!/1`).
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchTest.Helpers

  alias __MODULE__.ConnectionManager
  alias EvoGit.Adapters.Git
  alias EvoGit.VCT

  @async_wait_budget_ms 30_000

  setup context do
    setup_workbench(context)
  end

  describe "palette project window" do
    test "Windows drive roots are browsable from the project picker", %{conn: conn, tmp_dir: root} do
      path = Path.expand(root)
      view = browse_project_window(conn, "open", "Open Project by Path", path)
      picker = "#workbench-project-window"

      if match?({:win32, _}, :os.type()) do
        [drive | _] = Path.split(path)
        drive = String.downcase(drive)
        drive_button = ~s(#{picker} .project-picker-list button[phx-value-path="#{drive}"])

        view |> element("#project-picker-drives") |> render_click()
        render_async(view, @async_wait_budget_ms)
        assert has_element?(view, "#{picker} button[phx-click=open][disabled]")

        view |> element(drive_button) |> render_click()
        render_async(view, @async_wait_budget_ms)
        assert has_element?(view, ~s(#{picker} .project-picker-path span[title="#{drive}"]))
        assert has_element?(view, "#{picker} button[phx-click=open]:not([disabled])")

        view |> element("#{picker} button[phx-click=up]") |> render_click()
        render_async(view, @async_wait_budget_ms)
        assert has_element?(view, drive_button)
      else
        refute has_element?(view, "#project-picker-drives")
      end
    end

    test "Open Project by Path registers the repository and resolves to its workspace", %{
      conn: conn,
      tmp_dir: root
    } do
      path = Path.join(root, "existing project")
      File.mkdir!(path)
      expect_unregistered_project(path)

      view = browse_project_window(conn, "open", "Open Project by Path", path)

      view
      |> element(
        "#workbench-project-window button[phx-click=open]:not([disabled])",
        "Open workspace"
      )
      |> render_click()

      assert_project_window_destination(view, conn, path)
    end

    test "Create New Project registers the new directory and resolves to its workspace", %{
      conn: conn,
      tmp_dir: root
    } do
      name = "new project"
      path = Path.join(root, name)
      refute File.exists?(path)
      expect_unregistered_project(path)

      view = browse_project_window(conn, "create", "Create New Project", root)

      assert has_element?(
               view,
               "#workbench-project-window button[form=workbench-project-form]:not([disabled])",
               "Create"
             )

      view |> form("#workbench-project-form", %{"name" => name}) |> render_submit()

      assert_project_window_destination(view, conn, path)
    end
  end

  test "a repository path resolves to the workspace that owns it", %{
    conn: conn,
    tmp_dir: path
  } do
    assert {:ok, _} = Git.run(~w(init --template= -b main), path)

    assert {:ok, _} =
             Git.run(
               ~w(-c user.name=Workbench -c user.email=workbench@example.invalid
                  -c core.hooksPath=.git/hooks commit --no-gpg-sign --allow-empty -m Seed),
               path
             )

    expect_unregistered_project(path)

    # A repository PATH is not a project identity any more: the page resolves it
    # off-process to the workspace that owns it, and THAT point is the project.
    assert {:ok, workspace} = EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), path)
    assert workspace.point =~ "vct:///workspaces/"
    assert {:ok, found} = EvoDash.NodeContext.workspace_for_path(node(), path)
    assert found.point == workspace.point
    assert {:ok, link} = VCT.resolve(path)
    assert link.point =~ "vct:///projects/"

    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    wait_for(view, fn ->
      has_element?(view, workspace_overview() <> " [data-overview-point]", workspace.point)
    end)

    refute has_element?(view, "#{workspace_overview()} [data-overview-path]")
    assert_scoped_default_draft(view, workspace.point)

    # A workspace IS startable on its own point, so the scoped Assistant chat is
    # offered and no "open it through the picker" detour is rendered.
    overview_dom = view |> element(workspace_overview()) |> render() |> Floki.parse_fragment!()
    assert Floki.find(overview_dom, "a#overview-chat-assistant[href]") != []
    refute Floki.text(overview_dom) =~ ~r/\bproject picker\b/i
  end

  describe "project empty-tabs route" do
    test "leaving the overview for wb_home keeps the workspace scope but renders no view", %{
      conn: conn,
      tmp_dir: path
    } do
      name = "workspace with spaces"
      workspace = register_workspace!(path, name: name)
      seed_task!(path: path, objective: unique_phrase("empty-tabs"), status: :completed)
      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

      wait_for(view, fn ->
        has_element?(view, workspace_overview() <> " [data-overview-point]", workspace.point)
      end)

      assert has_element?(view, "#dashboard-root[data-workbench-compose=false]")
      assert_scoped_default_draft(view, workspace.point)
      wait_for_route_name(view, name)

      # This is the URL reached after the client closes the last open tab; no
      # client hook has to fix an incorrect server scope or display state.
      render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")

      assert_empty_workspace_view(view, workspace.point)
      assert route_scope(view).workbench_context_name == nil

      # The New Task composer still carries the workspace scope: its draft
      # scope is the workspace POINT, never an OS path.
      render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")

      assert has_element?(view, "#dashboard-root[data-workbench-compose=true] #task-form")
      refute has_element?(view, "#workbench-project-overview")
      assert_no_default_draft(view)

      assert has_element?(view, ~s([data-task-draft-scope="#{workspace.point}"]))

      wait_for_route_name(view, name)
    end

    test "switching the viewed node drops local scope and ignores the old target's connect event",
         %{
           conn: conn,
           tmp_dir: path
         } do
      workspace = register_workspace!(path)
      seed_task!(path: path, objective: unique_phrase("local-only"), status: :completed)
      {old_id, old_manager} = connecting_target!("Old workbench node")
      {current_id, current_manager} = connecting_target!("Current workbench node")
      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

      wait_for(view, fn ->
        has_element?(view, workspace_overview() <> " [data-overview-point]", workspace.point)
      end)

      # Keep the exact same workspace point throughout: a path-only scope check
      # cannot distinguish either pending remote context from the local one.
      for {id, name} <- [{old_id, "Old workbench node"}, {current_id, "Current workbench node"}] do
        direct = ~p"/projects?#{%{project: workspace.point, node: id}}"
        render_patch(view, direct)
        assert_patch(view, direct, @async_wait_budget_ms)
        assert has_element?(view, "#main-content p", "Connecting to #{name}…")
        assert_no_project_scope(view, id, workspace.point)

        target_path = ~p"/projects?#{%{project: workspace.point, wb_home: "1", node: id}}"
        render_patch(view, target_path)
        assert_patch(view, target_path, @async_wait_budget_ms)
        assert has_element?(view, "#main-content p", "Connecting to #{name}…")
      end

      assert_no_project_scope(view, current_id, workspace.point)
      shell = mount_shell(conn, view)
      assert has_element?(shell, "#workbench-history[hidden]")

      refute has_element?(
               shell,
               "#workbench-history-filters, #workbench-history-toggle, #workbench-git-toggle"
             )

      assert_stale_connect_ignored(view, old_id, old_manager, current_id, workspace.point)

      # A direct project URL also must not advertise a draft after a stale
      # connect notification, independent of the empty-tabs suppression.
      direct = ~p"/projects?#{%{project: workspace.point, node: current_id}}"
      render_patch(view, direct)
      assert_patch(view, direct, @async_wait_budget_ms)
      assert_stale_connect_ignored(view, old_id, old_manager, current_id, workspace.point)

      empty = ~p"/projects?#{%{project: workspace.point, wb_home: "1", node: current_id}}"
      render_patch(view, empty)
      assert_patch(view, empty, @async_wait_budget_ms)

      # Positive control: the same event from the CURRENT target reconnects the
      # page and preserves the empty-tabs URL (and so the workspace point).
      # A workspace cannot be validated against the remote host without a real
      # daemon, so only the URL/scope half is pinned here.
      connect_target(view, current_id, current_manager)
      uri = view |> assert_patch(@async_wait_budget_ms) |> URI.parse()
      assert uri.path == "/projects"

      assert URI.decode_query(uri.query) == %{
               "project" => workspace.point,
               "wb_home" => "1",
               "node" => current_id
             }

      render_patch(view, ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}")
      assert_empty_workspace_view(view, workspace.point)
    end
  end

  defp browse_project_window(conn, mode, label, path) do
    {:ok, view, _html} = live(conn, ~p"/projects")
    render_hook(view, "open_project_palette", %{})

    # The Workbench hook intercepts this button before its legacy phx-click
    # and sends the rendered mode to the mounted ProjectWindow component.
    trigger = "#project-omnibox button[data-workbench-project-window=#{mode}]"
    rendered = view |> element(trigger, label) |> render() |> Floki.parse_fragment!()
    assert [^mode] = Floki.attribute(rendered, "button", "data-workbench-project-window")

    render_hook(with_target(view, "#workbench-project-window-component"), "prepare", %{
      "mode" => mode
    })

    view |> form("#project-picker-path-form", %{"path" => path}) |> render_submit()
    render_async(view, @async_wait_budget_ms)

    assert has_element?(
             view,
             ~s(#workbench-project-window .project-picker-path [title="#{path}"]),
             path
           )

    view
  end

  defp assert_project_window_destination(view, conn, path) do
    # ProjectWindow links the repository and navigates to its raw path. The
    # registry's workspace point is the selection the overview consumes.
    {to, _flash} = assert_redirect(view, @async_wait_budget_ms)
    assert File.dir?(path)
    assert {:ok, link} = VCT.resolve(path)
    assert link.point =~ "vct:///projects/"

    %URI{path: "/projects", query: query} = URI.parse(to)
    assert URI.decode_query(query) == %{"project" => path}

    assert {:ok, workspace} = EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), path)
    assert workspace.point =~ "vct:///workspaces/"

    {:ok, overview, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")
    selector = workspace_overview()

    wait_for(overview, fn ->
      has_element?(overview, "#{selector} [data-overview-point]", workspace.point)
    end)

    refute has_element?(overview, "#{selector} [data-overview-path]")
    assert has_element?(overview, "#dashboard-root[data-workbench-compose=false]")
    assert_scoped_default_draft(overview, workspace.point)
  end

  # Opening an unregistered PATH makes the page LINK it and fold it into a new
  # workspace, so teardown forgets exactly what this test created whether the
  # assertion passed or not.
  defp expect_unregistered_project(path) do
    on_exit(fn ->
      # Teardown-only rescue: a cleanup failure must never mask a test failure.
      try do
        case EvoDash.NodeContext.workspace_for_path(node(), path) do
          {:ok, entry} -> EvoDash.NodeContext.delete_workspace(node(), entry.slug)
          {:error, _} -> :ok
        end

        case VCT.resolve(path) do
          {:ok, link} -> VCT.forget(link.point)
          {:error, _} -> :ok
        end
      rescue
        _ -> :ok
      end
    end)
  end

  defp assert_scoped_default_draft(view, point) do
    chat_link =
      ~s|a#overview-chat-assistant[href^="/assistant?"][data-phx-link=redirect]:not([aria-disabled=true]):not([hidden])|

    # Take both hrefs from the SAME settled render: the draft id belongs to
    # this navigation, and the hint must not mint a second id.
    overview = view |> render() |> Floki.parse_document!()
    assert [link] = Floki.find(overview, chat_link)
    assert Floki.text(link) =~ "Chat with Assistant"
    assert [chat_href] = Floki.attribute(link, "href")
    assert %URI{path: "/assistant", query: query} = URI.parse(chat_href)
    assert %{"wb_draft" => draft} = URI.decode_query(query)
    assert draft =~ ~r/\A[0-9a-f]{24}\z/
    assert chat_href == "/assistant?" <> URI.encode_query(wb_project: point, wb_draft: draft)

    assert Floki.attribute(overview, "#workbench-page", "data-workbench-default-draft") == [
             chat_href
           ]
  end

  defp connecting_target!(name) do
    id = unique_phrase("target")

    assert {:ok, _} =
             EvoGit.RemoteConnections.save(%{ssh_target: "user@host", id: id, name: name})

    manager = start_supervised!({ConnectionManager, id}, id: id)
    {id, manager}
  end

  defp connect_target(view, id, manager) do
    status = %{phase: :connected, node: "#{id}@127.0.0.1", last_error: nil}
    :ok = GenServer.call(manager, {:set_status, status}, @async_wait_budget_ms)
    send(view.pid, {:remote_connection_status, id, status})
  end

  defp assert_stale_connect_ignored(view, old_id, old_manager, current_id, point) do
    connect_target(view, old_id, old_manager)
    # The state round trip drains our send; render then flushes any patch
    # notification from the LiveViewTest proxy before the negative probe.
    :sys.get_state(view.pid, @async_wait_budget_ms)
    render(view)
    refute_patched(view)
    assert has_element?(view, "#main-content p", "Connecting to Current workbench node…")
    assert_no_project_scope(view, current_id, point)
  end

  # Preserve the requested POINT for reconnect, but publish no active project
  # or draft while the new node is still connecting.
  defp assert_no_project_scope(view, target_id, point) do
    assert has_element?(
             view,
             ~s(#workbench-page[data-workbench-node="#{target_id}"][data-workbench-project=""])
           )

    assert has_element?(view, "#dashboard-root[data-workbench-compose=false]:not([data-project])")

    assert %{current_node_id: ^target_id, workbench_project: nil, workbench_git_project: nil} =
             route_scope(view)

    %{socket: %{assigns: assigns}} = :sys.get_state(view.pid, @async_wait_budget_ms)
    assert assigns.workbench_reconnect_params["project"] == point
    refute has_element?(view, "#workbench-git-portal, #task-form")
    assert_no_default_draft(view)
  end
end
