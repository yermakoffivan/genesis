defmodule EvoDashWeb.ProjectsWorkbenchWorkspaceShellTest do
  use EvoDashWeb.ConnCase, async: true

  alias EvoDashWeb.WorkbenchTestClient, as: WorkbenchClient
  alias Phoenix.LiveView.Debug

  setup do
    fixture = EvoDash.Test.ConfigDir.isolate!("workbench_workspace_shell_config")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "workbench_workspace_shell_vct")

    %{fixture: fixture}
  end

  test "a private workspace roster change updates the already-bound Projects sidebar and title",
       %{conn: conn, fixture: fixture} do
    [first, second] =
      for dir <- ["first", "second"] do
        path = Path.join(fixture, dir)
        File.mkdir_p!(path)
        assert {:ok, checkout} = EvoGit.VCT.link(path)
        checkout.point
      end

    slug = "workbench-shell-#{System.unique_integer([:positive])}"
    name = "Sidebar workspace #{slug}"

    assert {:ok, %{point: point}} =
             EvoGit.VCT.create_workspace(name, [%{"point" => first}], slug: slug)

    {page, shell} = WorkbenchClient.mount(conn, ~p"/projects?#{%{project: point}}")
    transport_pid = self()

    assert {:ok, %{view: EvoDashWeb.ProjectsLive, parent_pid: nil, transport_pid: ^transport_pid}} =
             Debug.socket(page.pid)

    assert {:ok,
            %{view: EvoDashWeb.WorkbenchShell, parent_pid: nil, transport_pid: ^transport_pid}} =
             Debug.socket(shell.pid)

    await_overview(page, point, name)
    WorkbenchClient.bind_shell(page, shell)

    assert {:ok, %{assigns: %{active_binding: binding, pending_binding: nil}}} =
             Debug.socket(shell.pid)

    assert {revision, {^transport_pid, _}, %{workbench_project: ^point}} = binding

    sidebar = await_sidebar_count(shell, point, name, 1)
    assert_context_title(sidebar, name)

    assert {:ok, %{point: ^point}} = EvoGit.VCT.add_workspace_member(point, %{"point" => second})
    sidebar = await_sidebar_count(shell, point, name, 2)
    assert sidebar_rows(sidebar, point, name, 1) == []

    assert {:ok, %{point: ^point}} = EvoGit.VCT.remove_workspace_member(point, second)
    sidebar = await_sidebar_count(shell, point, name, 1)
    assert sidebar_rows(sidebar, point, name, 2) == []

    # The registry update refreshes recents before the browser submits the new
    # scope token. Keep that coverage separate from the scope-owned rail title.
    renamed = "Renamed sidebar workspace #{slug}"
    assert {:ok, %{point: ^point}} = EvoGit.VCT.rename_workspace(point, renamed)
    sidebar = await_sidebar_count(shell, point, renamed, 1)

    assert [row] = sidebar_rows(sidebar, point, renamed, 1)
    assert [label] = Floki.find(row, ".workbench-project-name")
    assert Floki.text(label) == renamed
    assert sidebar_rows(sidebar, point, name, 1) == []

    assert {:ok, %{assigns: %{active_binding: ^binding, pending_binding: nil}}} =
             Debug.socket(shell.pid)

    # Like the browser's page-marker hook, submit the renamed page's token to
    # the existing shell rather than mounting a replacement with a new seed.
    await_overview(page, point, renamed)
    WorkbenchClient.bind_shell(page, shell)

    assert {:ok,
            %{
              assigns: %{
                active_binding: {new_revision, {^transport_pid, _}, %{workbench_project: ^point}},
                pending_binding: nil
              }
            }} = Debug.socket(shell.pid)

    assert new_revision > revision
    assert_context_title(WorkbenchClient.html(shell) |> Floki.parse_fragment!(), renamed)
  end

  test "an empty workspace roster removes the loading hint and leaves no project rows", %{
    conn: conn
  } do
    {page, shell} = WorkbenchClient.mount(conn, ~p"/projects")

    # The join snapshot precedes any queued roster diffs, even for a fast read.
    loading = "#workbench-projects[data-workbench-projects-loading=true] > .workbench-hint"
    assert [hint] = Floki.find(Floki.parse_fragment!(WorkbenchClient.html(shell)), loading)
    assert Floki.text(hint) == "Loading…"

    idle =
      "#workbench-page[data-workbench-project=''] #workbench-idle " <>
        "[data-workbench-idle-projects]:not([hidden])"

    page_html =
      WorkbenchClient.await_html(page, "Projects' empty workbench", fn html ->
        Floki.find(Floki.parse_fragment!(html), idle) != []
      end)

    page_dom = Floki.parse_fragment!(page_html)
    assert [empty] = Floki.find(page_dom, idle)
    assert Floki.text(empty) |> String.trim() == "No workspaces"
    assert Floki.find(page_dom, "#workbench-project-loading") == []
    WorkbenchClient.bind_shell(page, shell)

    settled = "#workbench-projects[data-workbench-projects-loading=false]"
    create = "#workbench-new-project[data-workbench-attention=true]"

    sidebar =
      WorkbenchClient.await_html(shell, "the loaded empty workspace roster", fn html ->
        Floki.find(Floki.parse_fragment!(html), "#{settled} #{create}") != []
      end)

    assert [section] = Floki.find(Floki.parse_fragment!(sidebar), settled)
    assert Floki.find(section, ".workbench-hint, [data-workbench-project-row]") == []
  end

  test "a disconnected picker target contributes no rows to the Projects sidebar", %{
    conn: conn,
    fixture: fixture
  } do
    id = "disconnected-#{System.unique_integer([:positive])}"
    assert {:ok, _} = EvoGit.RemoteConnections.save(%{id: id, ssh_target: "user@host"})

    checkout = Path.join(fixture, "local-checkout")
    File.mkdir_p!(checkout)
    assert {:ok, link} = EvoGit.VCT.link(checkout)

    assert {:ok, %{point: point}} =
             EvoGit.VCT.create_workspace("Local workspace", [%{"point" => link.point}])

    # Use an explicit idle workspace so auto-activation cannot replace the
    # page's scope token while the shell is confirming its binding.
    path = ~p"/projects?#{%{project: point, wb_home: "1"}}"
    {page, shell} = WorkbenchClient.mount(conn, path)

    # The dock's Git identity is the workspace's PRIMARY member checkout, which
    # the page publishes once its roster lands. Wait for that last scope change
    # before confirming the binding, so the token cannot be superseded mid-flight.
    WorkbenchClient.await_html(page, "the workspace's Git checkout scope", fn html ->
      Floki.find(
        Floki.parse_fragment!(html),
        ~s(#workbench-page[data-workbench-git-project="#{checkout}"])
      ) != []
    end)

    WorkbenchClient.bind_shell(page, shell)

    # Binding can finish before the page's async remote-context load. Wait for
    # the configured target to reach the bound shell before checking its rows.
    WorkbenchClient.wait_for("configured target #{id} in the bound shell", fn ->
      %{socket: %{assigns: %{chrome: chrome}}} = :sys.get_state(shell.pid, 30_000)
      match?(%{workbench_project: ^point, remote_targets: [%{id: ^id}]}, chrome)
    end)

    # Drain the projection's diff so a previously settled local-only sidebar
    # cannot satisfy the row check while the new host list is still loading.
    WorkbenchClient.render(shell)

    sidebar = await_sidebar_count(shell, point, "Local workspace", 1)
    assert [row] = sidebar_rows(sidebar, point, "Local workspace", 1)
    assert Floki.attribute(row, "data-workbench-node") == [""]
    assert Floki.find(sidebar, ~s(#workbench-projects [data-workbench-node="#{id}"])) == []
  end

  defp await_overview(page, point, name) do
    WorkbenchClient.await_html(page, "workspace overview for #{name} at #{point}", fn html ->
      Floki.find(
        Floki.parse_fragment!(html),
        ~s(#workbench-page[data-workbench-project="#{point}"] #overview-title[data-overview-name="#{name}"])
      ) != []
    end)
  end

  defp assert_context_title(dom, name) do
    assert [title] = Floki.find(dom, ".workbench-tab-rail > .workbench-context-title")
    assert Floki.attribute(title, "title") == [name]
    assert Floki.text(title) |> String.trim() == name
  end

  defp await_sidebar_count(shell, point, name, count) do
    WorkbenchClient.await_html(shell, "#{name} at #{point} with #{count} members", fn html ->
      match?([_], sidebar_rows(Floki.parse_fragment!(html), point, name, count))
    end)
    |> Floki.parse_fragment!()
  end

  defp sidebar_rows(dom, point, name, count) do
    Floki.find(
      dom,
      ~s(#workbench-projects[data-workbench-projects-loading="false"] ) <>
        ~s([data-workbench-project-row][data-workbench-project-members="#{count}"] ) <>
        ~s(.workbench-project-link[data-workbench-project-point="#{point}"][data-workbench-project-name="#{name}"])
    )
  end
end
