Code.require_file("layouts_test_helper.exs", __DIR__)

defmodule EvoDashWeb.Components.WorkbenchTopBarTest do
  @moduledoc """
  The detached shell keeps the tab rail, the applicable dock controls, and the
  sidebar recents. The routed page keeps the Git portal and GitHub owner. Panel
  opening and focus are client behavior.
  """

  use EvoDashWeb.ConnCase, async: true

  import EvoDashWeb.LayoutsTest.Helpers, only: [parse: 1, render_app: 1]
  import Phoenix.LiveViewTest

  alias EvoDash.Test.Seam
  alias EvoDash.WorkbenchSidebarCache
  alias EvoDashWeb.{Layouts, WorkbenchComponent, WorkbenchGitHubOwner, WorkbenchTopBar}
  alias Phoenix.LiveView.{Channel, Debug}
  alias Phoenix.LiveViewTest.Diff
  alias Phoenix.Socket.{Message, Reply}

  @workspace "vct:///workspaces/example"
  @checkout "/repos/example"
  @remote_id "remote-example"
  @owner_id "workbench-github-owner-adapter"
  @git_pane "template#workbench-git-portal[data-phx-portal='#workbench-git'] #workbench-git-content"
  @issues "#{@git_pane} #workbench-git-github-issues"
  @sidebar_rows "#workbench-projects a[data-workbench-project]"
  @async_wait_budget_ms 30_000

  defmodule LayoutHost do
    # Use the page layout without router-only hooks so VCT broadcasts cannot
    # refresh the owner before the test sends an explicit update.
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
      tree = render_chrome(current_page: :tasks)

      assert_header_controls(tree, [])
      assert_empty_git_hosts(tree)
    end

    # The dock's two controls are independent gates on the CHROME inputs: the
    # page pairs them by resolution, so a workspace publishes its POINT for
    # History and its primary member's checkout for Git together. These tests
    # pin the gates themselves — a workspace whose checkout has not resolved
    # keeps History without a Git control, and a bare checkout keeps Git.
    test "a workspace point whose checkout has not resolved offers History only" do
      tree = render_chrome(workbench_project: @workspace)

      assert_header_controls(tree, [:history])
      assert_empty_git_hosts(tree)
    end

    test "a bare checkout without a History scope offers Git only" do
      assert_header_controls(render_chrome(workbench_git_project: @checkout), [:git])
    end

    test "a workspace with a local Git checkout offers exactly History and Git" do
      tree = render_chrome(workbench_project: @workspace, workbench_git_project: @checkout)

      assert_header_controls(tree, [:history, :git])
    end

    test "a pending project lookup keeps the History control mounted without a checkout" do
      scope = [workbench_history_scope_pending?: true]
      page = scope |> render_app() |> parse()
      chrome = render_chrome(scope)

      assert [_] = Floki.find(page, "#workbench-page[data-workbench-history-scope-pending=true]")
      assert_header_controls(chrome, [:history])
      assert [status] = Floki.find(chrome, "#workbench-history-content [role=status]")
      assert Floki.text(status) =~ "Resolving workspace"
    end

    test "a remote page awaiting its node does not offer Git for a supplied path" do
      tree =
        render_chrome(
          current_node_id: @remote_id,
          remote_targets: [%{id: @remote_id, name: "Remote"}],
          connection_statuses: %{@remote_id => %{phase: :connecting}},
          workbench_project: @workspace,
          workbench_git_project: @checkout
        )

      assert_header_controls(tree, [:history])
      assert_empty_git_hosts(tree)
    end

    test "an unscoped remote page has no dock controls" do
      tree = render_chrome(current_node_id: @remote_id, current_page: :tasks)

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

    workspace = seed_workspace!("Sidebar Workspace", repo_path("sidebar"))

    shell = join_tasks_shell(conn)
    {_shell, tree} = await_shell_tree(shell, @sidebar_rows, deadline())

    assert [row] = Floki.find(tree, @sidebar_rows)
    assert Floki.attribute(row, "data-workbench-project") == [workspace.point]
    assert Floki.attribute(row, "data-workbench-project-name") == ["Sidebar Workspace"]
    assert [href] = Floki.attribute(row, "href")
    assert %URI{path: "/projects", query: query} = URI.parse(href)
    assert URI.decode_query(query)["project"] == workspace.point

    assert_header_controls(tree, [])
  end

  describe "the detached sidebar's registry reads" do
    setup do
      EvoDash.Test.ConfigDir.isolate!("workbench_topbar_test_config")
      EvoDash.Test.IsolatedVCT.isolate!()
      EvoGit.Config.VersionState.complete_onboarding()
      :ok
    end

    for seed <- [:empty, :stale] do
      test "the #{seed} roster seeds the sidebar but does not cancel its one read", %{conn: conn} do
        %{point: point} = seed_workspace!("Registry workspace", repo_path("registry"))
        entries = registry_seed(unquote(seed))
        socket = %Phoenix.LiveView.Socket{transport_pid: self()}
        hosts = WorkbenchComponent.hosts([], %{})

        assert :ok =
                 WorkbenchSidebarCache.put(socket, :project_registry, {hosts, %{nil => entries}})

        vct = trace_registry_reads()
        shell = join_tasks_shell(conn, bind?: false)
        initial = root_dom(shell)

        # The join reply precedes the async result. The seed suppresses the
        # unseeded loading hint, even if it has no rows to show.
        assert [_] =
                 Floki.find(initial, "#workbench-projects[data-workbench-projects-loading=true]")

        assert Floki.find(initial, "#workbench-projects .workbench-hint") == []

        assert Floki.attribute(initial, @sidebar_rows, "data-workbench-project") ==
                 Enum.map(entries, & &1.point)

        selector = ~s(#{@sidebar_rows}[data-workbench-project="#{point}"])
        {_shell, tree} = await_shell_tree(shell, selector, deadline())
        assert [row] = Floki.find(tree, @sidebar_rows)
        assert Floki.attribute(row, "data-workbench-project-name") == ["Registry workspace"]
        assert_registry_read(vct)
      end
    end

    test "ordinary updates reuse the roster; explicit refresh reads it again", %{conn: conn} do
      %{point: alpha} = seed_workspace!("Workspace Alpha", repo_path("alpha"))
      vct = trace_registry_reads()
      # Do not bind to the routed page: its VCT subscription would refresh the
      # sidebar as soon as Beta is seeded, before our explicit update.
      shell = join_tasks_shell(conn, bind?: false)
      {shell, _tree} = await_shell_tree(shell, @sidebar_rows, deadline())
      assert_registry_read(vct)

      %{point: beta} = seed_workspace!("Workspace Beta", repo_path("beta"))

      Phoenix.LiveView.send_update(shell.pid, WorkbenchComponent,
        id: "workbench-projects",
        mode: :projects,
        project: alpha
      )

      {shell, tree} = await_shell_tree(shell, "#{@sidebar_rows}[aria-current=page]", deadline())
      assert Floki.attribute(tree, @sidebar_rows, "data-workbench-project") == [alpha]
      refute_registry_read(vct)

      Phoenix.LiveView.send_update(shell.pid, WorkbenchComponent,
        id: "workbench-projects",
        refresh: true
      )

      selector = ~s(#{@sidebar_rows}[data-workbench-project="#{beta}"])
      {_shell, tree} = await_shell_tree(shell, selector, deadline())

      assert Floki.attribute(tree, @sidebar_rows, "data-workbench-project") |> Enum.sort() ==
               Enum.sort([alpha, beta])

      assert_registry_read(vct)
    end
  end

  for seed <- [:empty, :stale] do
    @tag :tmp_dir
    test "the #{seed} registry seed still resolves the Issues footer, not a header button", %{
      conn: conn,
      tmp_dir: checkout
    } do
      EvoDash.Test.ConfigDir.isolate!("workbench_topbar_github_config")
      EvoDash.Test.IsolatedVCT.isolate!()
      workspace = seed_workspace!("Workspace with upstream", checkout)

      # Both seeds match the local host list, but neither contains this point.
      # The real read, not the seed, must supply the primary checkout to GitHub.
      entries = registry_seed(unquote(seed))

      Seam.put_all(
        github_runner: fn _node, path ->
          if path == checkout,
            do: {:ok, %{gh_available: true, owner: "acme", repo: "widgets"}},
            else: {:error, :unexpected_checkout}
        end
      )

      view = mount_git_page(conn, workspace.point, checkout, entries)
      tree = await_tree(view, @issues)

      # Assert the footer is actionable on the page before checking the chrome.
      assert [issues] = Floki.find(tree, @issues)
      assert Floki.attribute(issues, "data-github-push-target") == ["#workbench-github-owner"]
      assert [slug] = Floki.find(tree, "#{@git_pane} .workbench-git-github-slug")
      assert Floki.text(slug) =~ "acme/widgets"
      assert [_] = Floki.find(tree, "##{@owner_id} #workbench-github-owner")

      chrome = render_chrome(workbench_project: workspace.point, workbench_git_project: checkout)
      assert_header_controls(chrome, [:history, :git])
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

    test_pid = self()
    repos = %{initial => "initial", replacement => "replacement"}

    Seam.put_all(
      github_runner: fn _node, path ->
        send(test_pid, {:github_detected, path})
        {:ok, %{gh_available: true, owner: "acme", repo: Map.fetch!(repos, path)}}
      end
    )

    view = mount_git_page(conn, point, initial, [])
    initial_footer = "#{@issues}[title$='acme/initial']"
    replacement_footer = "#{@issues}[title$='acme/replacement']"
    await_tree(view, initial_footer)
    assert_receive {:github_detected, ^initial}, @async_wait_budget_ms

    # The isolated host does not subscribe to VCT updates. Change the primary
    # without changing the selected workspace, node, or layout checkout.
    assert {:ok, %{point: ^point}} =
             EvoGit.VCT.add_workspace_member(point, replacement_member, position: 0)

    Phoenix.LiveView.send_update(view.pid, WorkbenchGitHubOwner, id: @owner_id, project: point)

    # Drain work started by the plain update before checking the runner and the
    # footer, without relying on the owner's internal request key.
    _ = :sys.get_state(view.pid, @async_wait_budget_ms)
    tree = view |> render_async(@async_wait_budget_ms) |> parse()
    assert [_] = Floki.find(tree, initial_footer)
    assert Floki.find(tree, replacement_footer) == []
    refute_receive {:github_detected, _path}, 100

    Phoenix.LiveView.send_update(view.pid, WorkbenchGitHubOwner, id: @owner_id, refresh: true)

    tree = await_tree(view, replacement_footer)
    assert_receive {:github_detected, ^replacement}, @async_wait_budget_ms
    assert Floki.find(tree, initial_footer) == []
  end

  defp mount_git_page(conn, point, checkout, seed) do
    session = %{"checkout" => checkout, "project" => point, "seed" => seed}
    {:ok, view, _html} = live_isolated(conn, LayoutHost, session: session)
    view
  end

  defp registry_seed(:empty), do: []

  defp registry_seed(:stale),
    do: [%{point: "vct:///workspaces/previous", name: "Previous", members: []}]

  defp repo_path(name), do: Path.join(System.tmp_dir!(), "workbench_topbar_#{name}_repo")

  defp seed_workspace!(name, path) do
    {:ok, link} = EvoGit.VCT.link(path, name: Path.basename(path))

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => path, "point" => link.point}], [])

    workspace
  end

  defp render_chrome(scope), do: render_component(&Layouts.workbench_chrome/1, scope) |> parse()

  # The page may teleport before the shell receives a new route projection, so
  # both targets stay mounted even when there is no Git control or content.
  defp assert_empty_git_hosts(tree) do
    assert [{"aside", _, []}] =
             Floki.find(tree, "#workbench-git[hidden][data-panel-state=closed]")

    assert [{"div", _, []}] = Floki.find(tree, "#workbench-git-diff-host")
  end

  # LiveViewTest only connects the routed root. Normally join both roots and
  # bind them on the same transport; reader tests leave the shell unbound so
  # shared VCT broadcasts cannot contribute extra reads.
  defp join_tasks_shell(conn, opts \\ []) do
    path = ~p"/tasks"
    conn = conn |> Plug.Test.init_test_session(%{}) |> get(path)
    html = conn |> html_response(200) |> parse()

    transport = %Phoenix.Socket{
      endpoint: @endpoint,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer,
      private: %{connect_info: %{session: Plug.Conn.get_session(conn)}}
    }

    page =
      if Keyword.get(opts, :bind?, true) do
        join_root(transport, html, "[data-phx-main]", %{"url" => @endpoint.url() <> path})
      end

    shell = join_root(transport, html, "#workbench-shell", %{})
    if page, do: bind_tasks_shell(page, shell)
    shell
  end

  defp bind_tasks_shell(page, %{pid: pid, topic: topic}) do
    page_dom = root_dom(page)
    assert Floki.find(page_dom, "#workbench-git-portal") == []
    assert [token] = Floki.attribute(page_dom, "#workbench-page", "data-workbench-shell-scope")
    assert token != ""
    ref = "bind-tasks-shell"

    send(pid, %Message{
      topic: topic,
      ref: ref,
      event: "event",
      payload: %{"type" => "hook", "event" => "workbench_scope", "value" => %{"token" => token}}
    })

    assert_receive %Reply{topic: ^topic, ref: ^ref, status: :ok}, @async_wait_budget_ms

    await("shell binding to /tasks", fn ->
      assert {:ok, %{assigns: %{active_binding: binding, pending_binding: pending}}} =
               Debug.socket(pid)

      match?({_, _, %{current_page: :tasks}}, binding) and is_nil(pending)
    end)
  end

  defp join_root(transport, html, selector, params) do
    assert [root] = Floki.find(html, "#{selector}[data-phx-session]")
    assert [id] = Floki.attribute(root, "id")
    assert [session] = Floki.attribute(root, "data-phx-session")
    assert [static] = Floki.attribute(root, "data-phx-static")
    topic = "lv:#{id}"

    payload =
      Map.merge(
        %{"session" => session, "static" => static, "params" => %{"_mounts" => 0}},
        params
      )

    join = %Message{event: "phx_join", topic: topic, ref: "join-#{id}", payload: payload}
    starter = fn _, _, spec -> start_supervised(%{spec | id: topic, restart: :temporary}) end

    assert {:ok, %{rendered: diff}, pid} =
             Phoenix.Channel.Server.join(transport, Channel, join, starter: starter)

    %{pid: pid, topic: topic, rendered: Diff.merge_diff(%{}, diff)}
  end

  defp root_dom(root) do
    root.rendered |> Phoenix.LiveView.Diff.to_iodata() |> IO.iodata_to_binary() |> parse()
  end

  defp await_shell_tree(%{topic: topic} = shell, selector, deadline) do
    tree = root_dom(shell)

    if Floki.find(tree, selector) != [] do
      {shell, tree}
    else
      receive do
        %Message{topic: ^topic, event: "diff", payload: diff} ->
          shell = %{shell | rendered: Diff.merge_diff(shell.rendered, diff)}
          await_shell_tree(shell, selector, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("Timed out waiting for #{selector} in the detached shell")
      end
    end
  end

  defp await_tree(view, selector) do
    await(selector, fn ->
      tree = view |> render() |> parse()
      if Floki.find(tree, selector) != [], do: tree
    end)
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @async_wait_budget_ms

  defp await(description, check, deadline \\ deadline()) do
    cond do
      result = check.() ->
        result

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Timed out waiting for #{description}")

      true ->
        receive do
        after
          2 -> await(description, check, deadline)
        end
    end
  end

  # Witness the real GenServer call on this test's private registry. Trace only
  # this process; the VM removes the trace when the test process exits.
  defp trace_registry_reads do
    pid = Process.whereis(EvoGit.VCT.server())
    assert 1 = :erlang.trace(pid, true, [:receive])
    pid
  end

  defp assert_registry_read(pid) do
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, {:workspace_entries, _}}},
                   @async_wait_budget_ms

    refute_registry_read(pid)
  end

  defp refute_registry_read(pid) do
    refute_receive {:trace, ^pid, :receive, {:"$gen_call", _, {:workspace_entries, _}}}, 100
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

    # Scan the tab rail as well, so a retired action cannot escape the count.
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
