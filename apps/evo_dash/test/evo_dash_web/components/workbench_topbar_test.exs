Code.require_file("layouts_test_helper.exs", __DIR__)

defmodule EvoDashWeb.Components.WorkbenchTopBarTest do
  @moduledoc """
  The workbench header keeps the tab rail and only the applicable dock controls.
  Exercise the layout's scope inputs directly and the populated sidebar and
  GitHub footer through connected LiveViews. The nonvisual GitHub context still
  owns the node-matched selection fallback and resolves workspace points to
  repository paths. Panel opening and focus are client behavior.
  """

  use EvoDashWeb.ConnCase, async: true

  import EvoDashWeb.LayoutsTest.Helpers, only: [parse: 1, render_app: 1]
  import Phoenix.LiveViewTest

  alias EvoDash.Test.Seam
  alias EvoDash.WorkbenchSidebarCache
  alias EvoDashWeb.WorkbenchTopBar

  @workspace "vct:///workspaces/example"
  @checkout "/repos/example"
  @remote_id "remote-example"
  @topbar_id "workbench-top-actions"
  @async_wait_budget_ms 30_000

  defmodule LayoutHost do
    # NodeAware expects router params, which live_isolated does not supply.
    # Render the real layout without the dashboard's router-only mount hooks.
    use Phoenix.LiveView

    @impl true
    def mount(_params, %{"checkout" => checkout, "project" => point, "seed" => seed}, socket) do
      if connected?(socket) do
        hosts = EvoDashWeb.WorkbenchComponent.hosts([], %{})
        :ok = WorkbenchSidebarCache.put(socket, :project_registry, {hosts, %{nil => seed}})
      end

      {:ok, assign(socket, checkout: checkout, project: point)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <EvoDashWeb.Layouts.app
        flash={@flash}
        workbench_project={@project}
        workbench_git_project={@checkout}
      >
        Page content
      </EvoDashWeb.Layouts.app>
      """
    end
  end

  describe "header dock controls" do
    test "an unscoped local page has no dock controls" do
      tree = render_app(current_page: :tasks) |> parse()

      assert_header_controls(tree, [])
      assert Floki.find(tree, "#workbench-git, #workbench-git-diff-host") == []
    end

    test "a workspace point without a checkout offers History only" do
      tree = render_app(workbench_project: @workspace) |> parse()

      assert_header_controls(tree, [:history])
      assert Floki.find(tree, "#workbench-git, #workbench-git-diff-host") == []
    end

    test "a checkout without a History scope offers Git only" do
      tree = render_app(workbench_git_project: @checkout) |> parse()

      assert_header_controls(tree, [:git])
    end

    test "a workspace with a local Git checkout offers exactly History and Git" do
      tree =
        render_app(workbench_project: @workspace, workbench_git_project: @checkout) |> parse()

      assert_header_controls(tree, [:history, :git])
    end

    test "a pending project lookup keeps the History control mounted without a checkout" do
      tree = render_app(workbench_history_scope_pending?: true) |> parse()

      assert_header_controls(tree, [:history])
      assert [_] = Floki.find(tree, "#app-layout[data-workbench-history-scope-pending=true]")
      assert [status] = Floki.find(tree, "#workbench-history-content [role=status]")
      assert Floki.text(status) =~ "Resolving project"
    end

    test "a remote page awaiting its node does not offer Git for a supplied path" do
      tree =
        render_app(
          current_node_id: @remote_id,
          remote_targets: [%{id: @remote_id, name: "Remote"}],
          connection_statuses: %{@remote_id => %{phase: :connecting}},
          workbench_project: @workspace,
          workbench_git_project: @checkout
        )
        |> parse()

      assert_header_controls(tree, [:history])
      assert Floki.find(tree, "#workbench-git-diff-host") == []
    end

    test "an unscoped remote page has no dock controls" do
      tree = render_app(current_node_id: @remote_id, current_page: :tasks) |> parse()

      assert_header_controls(tree, [])
    end
  end

  describe "GitHub context selection" do
    test "active_project_path wins over project, which wins over the cache" do
      cached = {nil, "vct:///workspaces/remembered"}

      assert WorkbenchTopBar.resolve_selection(@workspace, @checkout, cached, nil) == @workspace
      assert WorkbenchTopBar.resolve_selection(nil, @checkout, cached, nil) == @checkout
    end

    test "the transport cache round-trips a selection only for its recorded node" do
      socket = %Phoenix.LiveView.Socket{transport_pid: self()}
      assert WorkbenchSidebarCache.get(socket, :active_project) == nil
      assert :ok = WorkbenchSidebarCache.put(socket, :active_project, {@remote_id, @workspace})

      cached = WorkbenchSidebarCache.get(socket, :active_project)
      assert cached == {@remote_id, @workspace}
      assert WorkbenchTopBar.resolve_selection(nil, nil, cached, @remote_id) == @workspace
      assert WorkbenchTopBar.resolve_selection(nil, nil, cached, nil) == nil
      assert WorkbenchTopBar.resolve_selection(nil, nil, {nil, @workspace}, nil) == @workspace
      assert WorkbenchTopBar.resolve_selection(nil, nil, {nil, @workspace}, @remote_id) == nil
    end

    test "malformed or absent cache entries do not yield a selection" do
      for cached <- [{nil, ""}, {nil, nil}, {nil, 42}, @workspace, %{}, :none, nil] do
        assert WorkbenchTopBar.resolve_selection(nil, nil, cached, nil) == nil
      end
    end

    test "without a transport the cache remains empty" do
      socket = %Phoenix.LiveView.Socket{}
      assert :ok = WorkbenchSidebarCache.put(socket, :active_project, {nil, @workspace})
      assert WorkbenchSidebarCache.get(socket, :active_project) == nil
    end
  end

  test "recent workspaces remain in the sidebar, not in the mounted Tasks header", %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("workbench_topbar_test_config")
    EvoDash.Test.IsolatedVCT.isolate!()
    EvoGit.Config.VersionState.complete_onboarding()

    path = Path.join(System.tmp_dir!(), "workbench_topbar_sidebar_repo")
    workspace = seed_workspace!("Sidebar Workspace", path)

    {:ok, view, _html} = live(conn, ~p"/tasks")
    selector = "#workbench-projects a[data-workbench-project]"
    tree = await_tree(view, selector)

    assert [row] = Floki.find(tree, selector)
    assert Floki.attribute(row, "data-workbench-project") == [workspace.point]
    assert Floki.attribute(row, "data-workbench-project-name") == ["Sidebar Workspace"]
    assert [href] = Floki.attribute(row, "href")
    assert %URI{path: "/projects", query: query} = URI.parse(href)
    assert URI.decode_query(query)["project"] == workspace.point

    assert_header_controls(tree, [])
  end

  for seed <- [:empty, :stale] do
    @tag :tmp_dir
    test "a #{seed} registry seed still resolves the Issues footer, not a header button", %{
      conn: conn,
      tmp_dir: checkout
    } do
      EvoDash.Test.ConfigDir.isolate!("workbench_topbar_github_config")
      EvoDash.Test.IsolatedVCT.isolate!()
      workspace = seed_workspace!("Workspace with upstream", checkout)

      # Both seeds match the local host list, but neither contains this point.
      # The real read, not the seed, must supply the primary checkout to GitHub.
      entries =
        case unquote(seed) do
          :empty -> []
          :stale -> [%{point: "vct:///workspaces/previous", name: "Previous", members: []}]
        end

      Seam.put_all(
        github_runner: fn _node, path ->
          if path == checkout,
            do: {:ok, %{gh_available: true, owner: "acme", repo: "widgets"}},
            else: {:error, :unexpected_checkout}
        end
      )

      session = %{"checkout" => checkout, "project" => workspace.point, "seed" => entries}

      {:ok, view, _html} = live_isolated(conn, LayoutHost, session: session)
      selector = "#workbench-git #workbench-git-github-issues"
      tree = await_tree(view, selector)

      # The footer must be actionable so that the header refutation cannot pass
      # just because upstream detection was skipped or failed.
      assert [issues] = Floki.find(tree, selector)
      assert Floki.attribute(issues, "data-github-push-target") == ["#workbench-github-owner"]
      assert [slug] = Floki.find(tree, "#workbench-git .workbench-git-github-slug")
      assert Floki.text(slug) =~ "acme/widgets"
      assert [_] = Floki.find(tree, "#workbench-github-owner")
      assert_header_controls(tree, [:history, :git])
    end
  end

  @tag :tmp_dir
  test "only refresh detects a new primary checkout for the same workspace", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    EvoDash.Test.ConfigDir.isolate!("workbench_topbar_github_config")
    EvoDash.Test.IsolatedVCT.isolate!()

    initial = Path.join(tmp_dir, "initial")
    replacement = Path.join(tmp_dir, "replacement")
    File.mkdir!(initial)
    File.mkdir!(replacement)
    %{point: point} = seed_workspace!("Workspace with changing primary", initial)
    {:ok, replacement_link} = EvoGit.VCT.link(replacement, name: "replacement")
    replacement_member = %{"path" => replacement, "point" => replacement_link.point}

    repos = %{initial => "initial", replacement => "replacement"}

    Seam.put_all(
      github_runner: fn _node, path ->
        {:ok, %{gh_available: true, owner: "acme", repo: Map.fetch!(repos, path)}}
      end
    )

    session = %{"checkout" => initial, "project" => point, "seed" => []}
    {:ok, view, _html} = live_isolated(conn, LayoutHost, session: session)
    selector = "#workbench-git #workbench-git-github-issues"
    initial_footer = "#{selector}[title$='acme/initial']"
    await_tree(view, initial_footer)
    assert {:workbench_registry, _ref} = request = registry_request(view)

    # The isolated host does not subscribe to VCT updates. Change the primary
    # without changing the selected workspace, node, or layout checkout.
    assert {:ok, %{point: ^point}} =
             EvoGit.VCT.add_workspace_member(point, replacement_member, position: 0)

    Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar,
      id: @topbar_id,
      project: point
    )

    # Same-sender state round trip: the update ran, but did not start a new
    # read. Checking the request key avoids waiting to prove a read didn't run.
    assert registry_request(view) == request
    assert has_element?(view, initial_footer)

    Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar,
      id: @topbar_id,
      refresh: true
    )

    await_tree(view, "#{selector}[title$='acme/replacement']")
  end

  defp registry_request(view) do
    {components, _, _} = :sys.get_state(view.pid, @async_wait_budget_ms).components

    Enum.find_value(components, fn
      {_cid, {WorkbenchTopBar, @topbar_id, assigns, _private, _prints}} ->
        assigns.registry_request

      _other ->
        nil
    end)
  end

  defp seed_workspace!(name, path) do
    {:ok, link} = EvoGit.VCT.link(path, name: Path.basename(path))

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => path, "point" => link.point}], [])

    workspace
  end

  # The sidebar read and the GitHub registry → upstream → footer chain settle
  # asynchronously. Wait for their positive DOM witness rather than sleeping.
  defp await_tree(view, selector) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms
    await_tree(view, selector, deadline)
  end

  defp await_tree(view, selector, deadline) do
    tree = view |> render() |> parse()

    cond do
      Floki.find(tree, selector) != [] ->
        tree

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Timed out waiting for #{selector}")

      true ->
        receive do
        after
          2 -> await_tree(view, selector, deadline)
        end
    end
  end

  defp assert_header_controls(tree, expected) do
    assert [header] = Floki.find(tree, "header.workbench-top")
    assert [_] = Floki.find(header, ".workbench-tab-rail #workbench-tabs")

    expected_ids = expected |> Enum.map(&"workbench-#{&1}-toggle") |> Enum.sort()

    control_ids =
      [header]
      |> Floki.filter_out(".workbench-tab-rail")
      |> Floki.find("button, a[href], summary, [role=button]")
      |> Enum.map(&(Floki.attribute(&1, "id") |> List.first()))
      |> Enum.sort()

    assert control_ids == expected_ids

    assert header
           |> Floki.attribute("#workbench-history-toggle, #workbench-git-toggle", "id")
           |> Enum.sort() == expected_ids

    # Scan the whole header as well: putting a retired action inside the tab
    # rail would otherwise evade the exact dock-control check above.
    assert Floki.find(
             header,
             "#workbench-recent, #workbench-recent-projects, .workbench-top-menu, " <>
               "[aria-label='Recent projects'], a[data-workbench-project]"
           ) == []

    assert Floki.find(
             header,
             "#workbench-github-button, #workbench-git-github-issues, " <>
               "[phx-click=open_github_issues], [data-github-push-target]"
           ) == []

    for panel <- expected do
      assert [button] = Floki.find(header, "button#workbench-#{panel}-toggle")
      assert Floki.attribute(button, "type") == ["button"]
      assert Floki.attribute(button, "aria-controls") == ["workbench-#{panel}"]
      assert Floki.attribute(button, "aria-expanded") == ["false"]
      assert [label] = Floki.attribute(button, "aria-label")
      refute String.trim(label) == ""
      assert [_] = Floki.find(tree, "aside#workbench-#{panel}[hidden][data-panel-state=closed]")
    end
  end
end
