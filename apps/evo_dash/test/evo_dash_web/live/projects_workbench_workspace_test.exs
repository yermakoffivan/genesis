defmodule EvoDashWeb.ProjectsWorkbenchWorkspaceTest do
  # The async ProjectsLive suite clears the shared VCT registry. This test
  # needs its actual registered links to survive the LiveView's async read.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoGit.VCT

  @async_wait_budget_ms 30_000
  @assigns_timeout_ms 30_000
  @wait_poll_ms 2

  # A workspace is an EXECUTABLE but READ-ONLY VIRTUAL NODE: its own VCT point
  # IS the selection, the draft scope and the task admission path (the core
  # rewrites it to the workspace's physical directory), and no member is ever
  # substituted as the execution target. Opening a member row leaves the
  # workspace for THAT member's own project.
  test "a workspace point is a read-only virtual node and a member opens its own project",
       %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("workbench_workspace_config")
    EvoGit.Config.VersionState.complete_onboarding()
    conn = Plug.Test.init_test_session(conn, %{})

    token = "workbench-workspace-#{System.pid()}-#{System.unique_integer([:positive])}"
    root = Path.join(System.tmp_dir!(), token)
    File.mkdir!(root)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(root) end)

    first = member!(root, "#{token}-first")
    second = member!(root, "#{token}-second")

    assert {:ok, workspace} =
             VCT.create_workspace(token, Enum.map([first, second], &%{"point" => &1.point}))

    on_exit(fn -> VCT.forget(workspace.point) end)

    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")

    # The workspace VIEWS arrive off-process (`{:workspaces_loaded, …}`), so wait
    # for the rendered frame carrying the resolved member rows; the project batch
    # resolves each member's VCT point, which is the member's draft scope later.
    await_workspace_members!(view, [first, second])
    await_project_links!(view, [first, second])

    # ── A. the point model: a workspace is selected BY ITS POINT ────────────
    assert assigns(view)[:active_project_path] == workspace.point
    assert assigns(view)[:workbench_reconnect_params]["project"] == workspace.point

    title = ~s(.workbench-tab-rail > .workbench-context-title[title="#{workspace.name}"])
    assert has_element?(view, title, workspace.name)

    assert has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    assert has_element?(view, "[data-overview-point]", workspace.point)
    assert has_element?(view, "[data-overview-name]", workspace.name)
    assert has_element?(view, "[data-overview-head]", "Not available for a virtual node")
    assert has_element?(view, "[data-overview-path]", "Grouping point — no OS path")
    assert has_element?(view, "#workbench-project-overview #virtual-node-read-only-note")
    assert has_element?(view, "[data-virtual-node-point]", workspace.point)

    # The POINT is the draft scope, and nothing is composing yet.
    assert has_element?(
             view,
             ~s(#dashboard-root[data-task-draft-project="#{workspace.point}"][data-task-draft-scope="#{workspace.point}"][data-workbench-compose="false"])
           )

    assert_no_git_surface(view, workspace)
    assert_member_rows(view, [first, second])
    assert_workspace_default_draft(view, workspace.point)

    # ── B. "New task" composes against the POINT — never a member ────────────
    view |> element("button#overview-new-task") |> render_click()

    composer_url = ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}"
    assert_patch(view, composer_url, @async_wait_budget_ms)

    assert has_element?(view, "#workbench-task-composer")

    assert has_element?(
             view,
             "#workbench-task-composer #virtual-node-read-only-note",
             workspace.point
           )

    # ONE read-only note: the composer's own notice, never a second copy.
    composer_doc =
      view |> element("#workbench-task-composer") |> render() |> Floki.parse_fragment!()

    assert length(Floki.find(composer_doc, "#virtual-node-read-only-note")) == 1

    # The configuration panel degrades honestly: Task Options stay (they are
    # per-run), while the Project Settings body is the one virtual-node note —
    # no genesis.toml form and no foreign-repository editor for a point that
    # owns no repository.
    assert has_element?(view, "#workbench-task-composer #task-options")

    # The mode capsule is LOCKED to evolution for a virtual node: both genesis
    # stops render disabled with the explanation, and evolve is the active mode.
    assert has_element?(view, "#mode-speed-capsule #mode-option-genesis_new[disabled]")
    assert has_element?(view, "#mode-speed-capsule #mode-option-genesis_existing[disabled]")
    assert has_element?(view, "#mode-speed-capsule #mode-capsule-virtual-node-hint")

    assert has_element?(
             view,
             "#mode-speed-capsule #mode-option-evolve_simple.capsule-item-active"
           )

    assert assigns(view)[:task_mode] == "evolve_simple"

    # The Project Settings body carries the VCT identity: the link point is the
    # workspace point, and the physical path arrives from the CORE (an async,
    # node/point-guarded read — never joined in the dashboard).
    assert has_element?(
             view,
             "#workbench-task-settings [data-project-link-point]",
             workspace.point
           )

    assert {:ok, physical_path} = VCT.physical_path(workspace.point)

    wait_until!("the workspace physical path did not land", fn ->
      has_element?(view, "#workbench-task-settings [data-project-physical-path]")
    end)

    assert has_element?(
             view,
             "#workbench-task-settings [data-project-physical-path]",
             physical_path
           )

    assert has_element?(
             view,
             "#workbench-task-composer #workbench-task-settings #project-settings-virtual-node[role=status]"
           )

    assert length(Floki.find(composer_doc, "#project-settings-virtual-node")) == 1
    assert Floki.find(composer_doc, "form[phx-submit=add_foreign_repo]") == []
    assert Floki.find(composer_doc, "form[phx-submit=save_foreign_repo]") == []
    assert Floki.find(composer_doc, "[phx-click=toggle_add_foreign_repo_form]") == []
    assert Floki.find(composer_doc, "#foreign-repo-path-input") == []
    refute Floki.text(composer_doc) =~ "genesis.toml found"
    refute Floki.text(composer_doc) =~ "Foreign Repositories"

    refute has_element?(view, "#workbench-project-overview")

    assert has_element?(
             view,
             ~s(#dashboard-root[data-workbench-compose="true"][data-task-draft-project="#{workspace.point}"][data-task-draft-scope="#{workspace.point}"])
           )

    overview_url = ~p"/projects?#{%{project: workspace.point}}"
    render_patch(view, overview_url)
    assert_patch(view, overview_url, @async_wait_budget_ms)
    assert has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")

    # ── C. a member row opens that member's OWN project ──────────────────────
    member_button = ~s(button[phx-click="overview_open_member"][phx-value-path="#{second.path}"])
    view |> element(member_button) |> render_click()

    member_url = ~p"/projects?#{%{project: second.path}}"
    assert_patch(view, member_url, @async_wait_budget_ms)

    assert has_element?(view, "#workbench-project-overview[data-overview-kind=project]")
    refute has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    assert has_element?(view, "[data-overview-path]", second.path)
    assert has_element?(view, "[data-overview-name]", second.name)
    refute has_element?(view, "[data-virtual-node-point]")
    refute has_element?(view, "[data-overview-head]")

    assert has_element?(
             view,
             ~s(.workbench-tab-rail > .workbench-context-title[title="#{second.name}"]),
             second.name
           )

    # The member IS the selected project now: its OS path is the URL/draft
    # project, its own VCT point is the draft scope, and the workspace point is
    # gone from every execution/selection surface.
    assert has_element?(
             view,
             ~s(#dashboard-root[data-task-draft-project="#{second.path}"][data-task-draft-scope="#{second.point}"])
           )

    refute has_element?(view, ~s(#dashboard-root[data-task-draft-project="#{workspace.point}"]))
    refute has_element?(view, ~s(#app-layout[data-workbench-project="#{workspace.point}"]))
    refute has_element?(view, ~s([title="#{workspace.name}"]))
    assert has_element?(view, ~s(#app-layout[data-workbench-project="#{second.path}"]))
    assert has_element?(view, ~s(#dashboard-root[data-project="#{second.path}"]))
    assert has_element?(view, "#workbench-git-toggle")
    assert has_element?(view, "#workbench-git")
    assert has_element?(view, "#workbench-history-toggle")

    assert has_element?(
             view,
             ~s(#workbench-history-project-filter option[selected][value="#{second.path}"])
           )

    # ── D. the empty workbench stays scoped to the workspace POINT ───────────
    empty_url = ~p"/projects?#{%{project: workspace.point, wb_home: "1"}}"
    render_patch(view, empty_url)
    assert_patch(view, empty_url, @async_wait_budget_ms)

    # A workspace owns no project window: `workbench_project` is nil, so the
    # empty workbench shows its "No projects" line — NOT the "No window
    # selected" one, which needs an open project.
    assert has_element?(view, "#workbench-idle[role=status]")
    assert has_element?(view, "[data-workbench-idle-projects]:not([hidden])", "No projects")
    refute has_element?(view, "[data-workbench-idle-window]:not([hidden])")

    refute has_element?(view, "#workbench-project-overview")
    refute has_element?(view, "#task-form")
    refute has_element?(view, "#app-layout[data-workbench-default-draft]")

    assert has_element?(
             view,
             ~s(#dashboard-root[data-task-draft-project="#{workspace.point}"][data-task-draft-scope="#{workspace.point}"][data-workbench-compose="false"])
           )
  end

  # A workspace owns no checkout: `workbench_git_project` is nil, so the layout
  # renders NO Git toggle and NO Git/Source-Control pane — never the `vct:`
  # point and never a substituted member path.
  defp assert_no_git_surface(view, workspace) do
    refute has_element?(view, "#workbench-git-toggle")
    refute has_element?(view, "#workbench-git")
    refute has_element?(view, "#workbench-git-diff-host")
    refute has_element?(view, "#workbench-history-toggle")

    # `#dashboard-root[data-project]` takes the workbench project's OS path; a
    # workspace has none, so a nil value renders NO attribute at all.
    refute has_element?(view, ~s(#dashboard-root[data-project]))
    # `#app-layout[data-workbench-project]` is always present, EMPTY when the
    # selection is not a project.
    assert has_element?(view, ~s(#app-layout[data-workbench-project=""]))

    # History is never scoped to a workspace: the project filter (and with it
    # every option value) does not exist for it.
    refute has_element?(view, "#workbench-history-project-filter")
    refute has_element?(view, "#workbench-history-filters")

    history_html = view |> element("#workbench-history") |> render()
    refute history_html =~ workspace.point
  end

  # Every RESOLVED member is offered as its own project row, and NO member is
  # ever presented as the workspace's execution target.
  defp assert_member_rows(view, members) do
    doc = view |> element("#workbench-project-overview") |> render() |> Floki.parse_fragment!()

    for member <- members do
      row = doc |> Floki.find("li") |> Enum.find(&(Floki.text(&1) =~ member.path))
      assert row, "workspace member #{member.path} was not listed in the overview"
      assert Floki.text(row) =~ member.name

      assert [button] = Floki.find(row, ~s(button[phx-click="overview_open_member"]))
      assert Floki.attribute(button, "phx-value-path") == [member.path]
      assert Floki.text(button) =~ "Open member project"
    end

    refute has_element?(view, "[data-overview-execution-member]")
    refute has_element?(view, "#overview-member-form")
    refute has_element?(view, "[data-overview-no-member]")
    refute has_element?(view, "[data-overview-missing]")
  end

  defp assert_workspace_default_draft(view, workspace_point) do
    dom = view |> render() |> Floki.parse_fragment!()
    assert [href] = Floki.attribute(dom, "a#overview-chat-assistant", "href")
    assert %URI{path: "/assistant", query: query} = URI.parse(href)
    assert %{"wb_project" => ^workspace_point, "wb_draft" => draft_id} = URI.decode_query(query)
    assert draft_id =~ ~r/\A[0-9a-f]{24}\z/
    assert Floki.attribute(dom, "#app-layout", "data-workbench-default-draft") == [href]
  end

  defp member!(root, name) do
    path = Path.join(root, name)
    File.mkdir!(path)
    assert {:ok, link} = VCT.link(path, name: name)
    on_exit(fn -> VCT.forget(link.point) end)
    link
  end

  defp await_workspace_members!(view, members) do
    wait_until!("workspace members did not resolve", fn ->
      Enum.all?(members, fn member ->
        has_element?(
          view,
          ~s(button[phx-click="overview_open_member"][phx-value-path="#{member.path}"])
        )
      end)
    end)
  end

  defp await_project_links!(view, members) do
    wait_until!("the project registry did not load the member links", fn ->
      projects = assigns(view)[:projects] || []

      Enum.all?(members, fn member ->
        Enum.any?(projects, fn project ->
          Map.get(project, :path) == member.path and Map.get(project, :point) == member.point
        end)
      end)
    end)
  end

  # Deterministic bounded poll (2 ms cadence, 30 s budget): every async page load
  # here is a supervised off-process token, so only the rendered outcome settles.
  defp wait_until!(message, fun) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms
    poll!(message, fun, deadline)
  end

  defp poll!(message, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("#{message} (#{@async_wait_budget_ms} ms)")

      true ->
        Process.sleep(@wait_poll_ms)
        poll!(message, fun, deadline)
    end
  end

  defp assigns(view), do: :sys.get_state(view.pid, @assigns_timeout_ms).socket.assigns
end
