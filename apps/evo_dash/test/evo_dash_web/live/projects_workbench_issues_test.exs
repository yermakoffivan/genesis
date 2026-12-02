defmodule EvoDashWeb.ProjectsWorkbenchIssuesTest.Host do
  @moduledoc false
  use Phoenix.LiveView
  on_mount(EvoDashWeb.LiveHooks.WorkbenchPage)

  # A workspace point scopes History and task admission; a checkout-scoped
  # surface supplies a separate OS path to Source Control. The workspace
  # overview itself does not select an individual checkout.
  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       selection: Map.fetch!(session, "selection"),
       checkout: Map.fetch!(session, "checkout"),
       other: Map.get(session, "other"),
       launch: Map.get(session, "launch", %{})
     )}
  end

  @impl true
  def handle_event("switch_checkout", _params, socket) do
    {checkout, selection} = socket.assigns.other
    {:noreply, assign(socket, checkout: checkout, selection: selection, other: nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%!-- The test proxy exposes nested LiveViews, not the routed root layout's
         sibling root. Nest the real shell without seeding its scope so the
         connected page must still bind it over the same transport. --%>
    {live_render(@socket, EvoDashWeb.WorkbenchShell, id: "workbench-shell")}
    <EvoDashWeb.Layouts.app
      flash={@flash}
      current_page={:dashboard}
      workbench_project={@selection}
      workbench_context_name={Path.basename(@selection)}
      active_project_path={@selection}
      workbench_git_project={@checkout}
      workbench_launch={@launch}
    >
      <button :if={@other} type="button" phx-click="switch_checkout">Switch checkout</button>
    </EvoDashWeb.Layouts.app>
    """
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchIssuesTest.Harness do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Phoenix.LiveViewTest

  alias EvoDash.NodeContext
  alias EvoDash.Test.Seam
  alias EvoDashWeb.ProjectsWorkbenchIssuesTest.Host

  @endpoint EvoDashWeb.Endpoint
  @budget 30_000
  @panel "#workbench-git-content"
  @issues "#{@panel} #workbench-git-github-issues"
  @modal "#github-issues-modal"

  def setup_fixture(conn) do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "workbench-issues-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(tmp_dir) end)
    EvoDash.Test.ConfigDir.isolate!("evogit_workbench_issues_config")
    EvoGit.Config.VersionState.complete_onboarding()

    # No test can reach gh. Override only the runner(s) the case exercises.
    Seam.put_all(
      github_runner: fn _node, _path -> {:ok, upstream()} end,
      github_issues_runner: fn _node, _path, _opts -> {:ok, []} end,
      github_issue_markdown_runner: fn _node, _path, _number -> {:error, :gh_not_available} end
    )

    {Plug.Test.init_test_session(conn, %{}), tmp_dir}
  end

  def mount_git!(conn, path, point, extra_session \\ %{}) do
    session = Map.merge(%{"checkout" => path, "selection" => point}, extra_session)
    {:ok, view, _html} = live_isolated(conn, Host, session: session)
    refresh_git(view, point)
    view
  end

  defp bind_shell!(view, point) do
    assert shell = find_live_child(view, "workbench-shell")

    assert [token] =
             view
             |> element("#workbench-page")
             |> render()
             |> Floki.parse_fragment!()
             |> Floki.find("#workbench-page")
             |> Floki.attribute("data-workbench-shell-scope")

    shell |> render_hook("workbench_scope", %{"token" => token})

    # Observe the projected selection, not only a toggle that might still
    # be present from the previous binding.
    await_element(shell, ".workbench-context-title", Path.basename(point))
    shell
  end

  def refresh_git(view, point) do
    shell = bind_shell!(view, point)
    assert has_element?(shell, ".workbench-top #workbench-git-toggle", "Git")
    assert has_element?(shell, "#workbench-git[hidden]")

    # The browser's toggle asks the PAGE's Git component for a snapshot. Read
    # the same event and target from its rendered refresh control in the portal.
    assert [refresh] = git_nodes(view, "#{@panel} #workbench-git-refresh:not([disabled])")
    assert ["git_refresh"] = Floki.attribute(refresh, "phx-click")
    assert [target] = Floki.attribute(refresh, "phx-target")
    view |> with_target(target) |> render_hook("git_refresh", %{})
  end

  defp git_nodes(view, selector) do
    view
    |> element("template#workbench-git-portal[data-phx-portal='#workbench-git']")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
  end

  def open_issues(view) do
    await_git_element(view, @issues, "Issues")

    # Follow the rendered footer's hook and page-owned target.
    assert [footer] = git_nodes(view, @issues)
    assert Floki.attribute(footer, "phx-hook") == ["WorkbenchGitHub"]
    assert [target] = Floki.attribute(footer, "data-github-push-target")
    assert has_element?(view, target)
    view |> with_target(target) |> render_hook("open_github_issues", %{})
  end

  def close_issues(view) do
    view |> element("#{@modal} button[phx-click='close_github_modal']") |> render_click()
  end

  def has_git_element?(view, selector, text \\ nil) do
    Enum.any?(git_nodes(view, selector), fn node ->
      is_nil(text) or String.contains?(Floki.text(node), text)
    end)
  end

  def await_element(view, selector, text) do
    await_rendered(fn -> has_element?(view, selector, text) end, selector, text)
  end

  def await_git_element(view, selector, text) do
    await_rendered(fn -> has_git_element?(view, selector, text) end, selector, text)
  end

  defp await_rendered(matches?, selector, text) do
    deadline = System.monotonic_time(:millisecond) + @budget
    assert await_match(matches?, deadline), "expected #{inspect(selector)} with #{inspect(text)}"
  end

  defp await_match(matches?, deadline) do
    cond do
      matches?.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(2)
        await_match(matches?, deadline)
    end
  end

  def wait_for_release(test_pid, marker) do
    ref = Process.monitor(test_pid)

    receive do
      ^marker -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^test_pid, reason} -> exit({:test_ended, reason})
    after
      @budget -> exit({:test_did_not_release, marker})
    end
  end

  def release_worker(worker, marker) do
    ref = Process.monitor(worker)
    send(worker, marker)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, @budget
  end

  def create_workspace!(tmp_dir, name, opts \\ []) do
    path = Path.join(tmp_dir, name)
    create_checkout!(path, opts)
    assert {:ok, link} = EvoGit.VCT.link(path, name: name)
    members = [%{"path" => path, "point" => link.point}]
    assert {:ok, workspace} = NodeContext.create_workspace(node(), name, nil, members, [])
    {path, workspace.point}
  end

  def create_checkout!(path, opts) do
    File.mkdir_p!(path)
    File.write!(Path.join(path, "CONTEXT.md"), "# Test project\n")
    git!(path, ~w(init --template= -b main))

    if Keyword.get(opts, :commit?, true) do
      git!(path, ~w(-c user.name=Workbench -c user.email=workbench@example.invalid
                    -c core.hooksPath=.git/hooks commit --allow-empty --no-gpg-sign -m fixture))
    end
  end

  def git!(path, args) do
    {output, status} =
      System.cmd(EvoGit.Executable.resolve("git"), args, cd: path, stderr_to_stdout: true)

    assert status == 0, "git #{inspect(args)} in #{path} failed: #{output}"
  end

  def upstream do
    %{owner: "acme", repo: "widgets", gh_available: true, url: "https://github.com/acme/widgets"}
  end

  def issue(overrides \\ %{}) do
    Map.merge(
      %{
        number: 42,
        title: "Fix the thing",
        state: "open",
        labels: ["bug"],
        url: "https://github.com/acme/widgets/issues/42",
        author: "octocat",
        created_at: "2026-08-01T10:00:00Z"
      },
      overrides
    )
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchIssuesTest do
  # The private registry still broadcasts notifications on the shared VCT PubSub.
  use EvoDashWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchIssuesTest.Harness

  alias EvoDash.Test.Seam

  @budget 30_000
  @panel "#workbench-git-content"
  @issues "#{@panel} #workbench-git-github-issues"
  @modal "#github-issues-modal"

  setup %{conn: conn} do
    {conn, tmp_dir} = setup_fixture(conn)
    EvoDash.Test.IsolatedVCT.isolate!()
    {path, point} = create_workspace!(tmp_dir, "widgets")
    {:ok, conn: conn, tmp_dir: tmp_dir, path: path, point: point}
  end

  test "the workspace overview binds Git through its primary member but offers no header Issues",
       %{
         conn: conn,
         point: point
       } do
    conn = get(conn, ~p"/projects?#{%{project: point}}")
    dom = conn |> html_response(200) |> Floki.parse_document!()
    assert [_] = Floki.find(dom, "#workbench-shell .workbench-top #workbench-history-toggle")
    # The disconnected document has no resolved member checkout yet, so the
    # shell binds no Git control there; after connect the Git dock is bound to
    # the PRIMARY MEMBER's OS path.
    assert [] = Floki.find(dom, "#workbench-shell .workbench-top #workbench-git-toggle")
    assert [] = Floki.find(dom, "#workbench-shell .workbench-top #workbench-recent")
    refute Floki.text(Floki.find(dom, "#workbench-shell .workbench-top")) =~ "GitHub Issues"

    # The routed root's connected handle is for the page, not its sibling shell.
    {:ok, view, _html} = live(conn)
    render_async(view, @budget)
    assert has_element?(view, "#workbench-page[data-workbench-project='#{point}']")
    # The Git pane (and its Source Control footer) belongs to the routed page
    # even with no tab open; the header keeps no Issues button of its own.
    assert has_element?(view, "#workbench-git-portal")
    refute has_element?(view, "#workbench-github-button")
    refute has_element?(view, @modal)
  end

  test "the top bar has only History and local Git; Source Control shows branch and upstream", %{
    conn: conn,
    path: path,
    point: point
  } do
    # Configure actual tracking refs without contacting a remote.
    git!(path, ~w(remote add origin https://github.com/acme/widgets.git))
    git!(path, ~w(update-ref refs/remotes/origin/main HEAD))
    git!(path, ~w(branch --set-upstream-to=origin/main main))

    view = mount_git!(conn, path, point)
    await_git_element(view, @issues, "Issues")

    await_git_element(
      view,
      "#{@panel} .workbench-git-summary [title='origin/main']",
      "origin/main"
    )

    shell = find_live_child(view, "workbench-shell")

    topbar =
      shell
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("header.workbench-top")
      |> Floki.filter_out(".workbench-tab-rail")

    controls = Floki.find(topbar, "a, button, summary")
    assert length(controls) == 2

    assert controls |> Floki.attribute("id") |> Enum.sort() ==
             ["workbench-git-toggle", "workbench-history-toggle"]

    assert Floki.find(topbar, "#workbench-top-actions") == []
    assert Floki.find(topbar, "[phx-click='open_github_issues']") == []
    refute has_element?(shell, ".workbench-top", "Recent projects")
    refute has_element?(shell, ".workbench-top", "GitHub Issues")
    refute has_element?(shell, ".workbench-top #workbench-git-github-issues")
    refute has_element?(view, "#workbench-github-button")

    assert has_git_element?(view, "#{@panel} .workbench-git-eyebrow", "Source control")
    assert has_git_element?(view, "#{@panel} .workbench-git-branchbar button", "main")
    assert has_git_element?(view, "#{@panel} .workbench-git-github-slug", "acme/widgets")
    refute has_element?(view, @modal)
  end

  test "Issues opens with loading and renders issue rows, links and filters", %{
    conn: conn,
    path: path,
    point: point
  } do
    test_pid = self()

    Seam.put(:github_issues_runner, fn node, path, opts ->
      send(test_pid, {:fetching_issues, node, path, opts, self()})
      wait_for_release(test_pid, :release_issues)
      {:ok, [issue()]}
    end)

    view = mount_git!(conn, path, point)
    open_issues(view)

    local_node = node()
    assert_receive {:fetching_issues, ^local_node, ^path, [state: "open"], worker}, @budget
    assert has_element?(view, "#{@modal} .loading.loading-spinner")
    assert has_element?(view, @modal, "Loading issues…")

    release_worker(worker, :release_issues)
    await_element(view, "#{@modal} li", "Fix the thing")

    assert has_element?(view, "#{@modal} li", "#42")
    assert has_element?(view, "#{@modal} li .badge-success", "Open")
    assert has_element?(view, "#{@modal} li .badge-outline", "bug")
    assert has_element?(view, "#{@modal} li", "octocat")
    assert has_element?(view, "#{@modal} li", "2026-08-01")

    assert has_element?(
             view,
             ~s(#{@modal} a[href="https://github.com/acme/widgets/issues/42"][target="_blank"])
           )

    for {filter, label} <- [{"open", "Open"}, {"closed", "Closed"}, {"all", "All"}] do
      assert has_element?(view, filter_button(filter), label)
    end

    close_issues(view)
    refute has_element?(view, @modal)
    assert has_git_element?(view, @issues)
  end

  test "Open, Closed and All refetch with canonical state options and replace the rows", %{
    conn: conn,
    path: path,
    point: point
  } do
    test_pid = self()

    Seam.put(:github_issues_runner, fn _node, _path, opts ->
      send(test_pid, {:issue_opts, opts})
      state = Keyword.fetch!(opts, :state)

      {:ok,
       [
         issue(%{
           title: "Results for #{state}",
           state: if(state == "all", do: "open", else: state)
         })
       ]}
    end)

    view = mount_git!(conn, path, point)
    open_issues(view)
    assert_receive {:issue_opts, [state: "open"]}, @budget
    await_element(view, "#{@modal} li", "Results for open")

    for {state, previous} <- [{"closed", "open"}, {"all", "closed"}, {"open", "all"}] do
      view |> element(filter_button(state)) |> render_click()
      assert_receive {:issue_opts, [state: ^state]}, @budget
      await_element(view, "#{@modal} li", "Results for #{state}")
      refute has_element?(view, "#{@modal} li", "Results for #{previous}")
    end
  end

  test "renders the state-specific empty issue lists", %{conn: conn, path: path, point: point} do
    view = mount_git!(conn, path, point)
    open_issues(view)
    await_element(view, @modal, "No open issues")

    view |> element(filter_button("closed")) |> render_click()
    await_element(view, @modal, "No closed issues")

    view |> element(filter_button("all")) |> render_click()
    await_element(view, @modal, "No issues")
    refute has_element?(view, "#{@modal} button[phx-click='github_fix_issue']")
  end

  test "renders an issue-list error inline rather than as a page flash", %{
    conn: conn,
    path: path,
    point: point
  } do
    test_pid = self()

    Seam.put(:github_issues_runner, fn node, checkout, opts ->
      send(test_pid, {:fetching_issue_list_error, node, checkout, opts})
      {:error, {:gh, 1, "gh auth login required"}}
    end)

    view = mount_git!(conn, path, point)
    open_issues(view)

    local_node = node()
    assert_receive {:fetching_issue_list_error, ^local_node, ^path, [state: "open"]}, @budget

    # The Git footer is portaled to the shell; its target still renders the
    # issues modal in the page alongside (not inside) the page flash group.
    modal = "#workbench-github-owner #{@modal}"
    await_element(view, "#{modal} [role='alert']", ~r/\Agh auth login required\z/)
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#{modal} .loading.loading-spinner")
  end

  test "a failed markdown fetch keeps the issue modal open and re-enables Fix", %{
    conn: conn,
    path: path,
    point: point
  } do
    test_pid = self()
    fix = "#{@modal} button[phx-value-number='42']"

    Seam.put(:github_issues_runner, fn _node, _path, _opts -> {:ok, [issue()]} end)

    Seam.put(:github_issue_markdown_runner, fn _node, path, number ->
      send(test_pid, {:fetching_markdown, path, number, self()})
      wait_for_release(test_pid, :release_markdown)
      {:error, {:gh, 1, "HTTP 401: Bad credentials"}}
    end)

    view = mount_git!(conn, path, point)
    open_issues(view)
    await_element(view, fix, "Fix")
    view |> element(fix) |> render_click()

    assert_receive {:fetching_markdown, ^path, 42, worker}, @budget
    assert has_element?(view, fix <> "[disabled]")
    release_worker(worker, :release_markdown)

    await_element(view, "#{@modal} #github-fix-error[role='alert']", "HTTP 401: Bad credentials")
    assert has_element?(view, fix <> ":not([disabled])", "Fix")
    refute has_element?(view, "#flash-error")
    refute has_element?(view, @modal, "Could not load GitHub issues")

    close_issues(view)
    open_issues(view)
    await_element(view, fix, "Fix")
    refute has_element?(view, "#{@modal} #github-fix-error")
  end

  test "a launch refusal stays in the modal after markdown fetch succeeds", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    # This uniquely named workspace is private to the test VCT. Even if the
    # launch guard regresses, the global TaskRegistry cannot admit its point.
    {path, point} = create_workspace!(tmp_dir, Path.basename(tmp_dir), commit?: false)

    assert %{model_selections: []} =
             bundle = EvoDashWeb.ProjectsLive.Project.load_model_selection()

    launch = %{model_selection: bundle, model_selection_ready?: true}
    test_pid = self()

    Seam.put(:github_issues_runner, fn _node, _path, _opts -> {:ok, [issue()]} end)

    Seam.put(:github_issue_markdown_runner, fn _node, checkout, number ->
      send(test_pid, {:refused_fix_markdown, checkout, number})
      {:ok, "# GitHub Issue #42"}
    end)

    view = mount_git!(conn, path, point, %{"launch" => launch})
    open_issues(view)
    fix = "#{@modal} button[phx-value-number='42']"
    await_element(view, fix, "Fix")
    view |> element(fix) |> render_click()

    assert_receive {:refused_fix_markdown, ^path, 42}, @budget

    await_element(
      view,
      "#{@modal} #github-fix-error[role='alert']",
      "Configure a model on this server before launching a task."
    )

    assert has_element?(view, fix <> ":not([disabled])", "Fix")
    refute has_element?(view, "#flash-info", "task started")
  end

  test "without a GitHub upstream, Source Control remains but Issues is unavailable", %{
    conn: conn,
    path: path,
    point: point
  } do
    assert_unavailable(conn, point, path, {:error, :no_github_upstream})
  end

  test "without gh, Source Control remains but Issues is unavailable", %{
    conn: conn,
    path: path,
    point: point
  } do
    assert_unavailable(conn, point, path, {:ok, %{upstream() | gh_available: false}})
  end

  test "switching workspaces clears Issues, and a late list cannot reopen it", %{
    conn: conn,
    path: path,
    point: point,
    tmp_dir: tmp_dir
  } do
    {other_path, other_point} = create_workspace!(tmp_dir, "other")
    test_pid = self()

    Seam.put(:github_runner, fn _node, candidate ->
      send(test_pid, {:detected, candidate, self()})

      if candidate == other_path do
        wait_for_release(test_pid, :release_detection)
        {:error, :no_github_upstream}
      else
        {:ok, upstream()}
      end
    end)

    Seam.put(:github_issues_runner, fn _node, candidate, _opts ->
      send(test_pid, {:fetching_for, candidate, self()})
      wait_for_release(test_pid, :release_issues)
      {:ok, [issue()]}
    end)

    view = mount_git!(conn, path, point, %{"other" => {other_path, other_point}})
    assert_receive {:detected, ^path, _worker}, @budget
    await_git_element(view, "#{@panel} .workbench-git-github-slug", "acme/widgets")
    open_issues(view)
    assert_receive {:fetching_for, ^path, issue_worker}, @budget

    view |> element("button", "Switch checkout") |> render_click()
    refresh_git(view, other_point)

    assert_receive {:detected, ^other_path, detection_worker}, @budget
    refute has_git_element?(view, @issues)
    refute has_element?(view, @modal)

    # Witness the old success reaching the owner while the new detection is
    # still parked; worker exit alone is not proof the LiveView processed it.
    owner = view.pid
    assert 1 = :erlang.trace(owner, true, [:receive])
    release_worker(issue_worker, :release_issues)

    assert_receive {:trace, ^owner, :receive,
                    {:phoenix, :async_result,
                     {:start,
                      {_, _, {:github_issues_result, ^path, _, "open", _},
                       {:ok, {:github_request, _, {:ok, [%{number: 42}]}}}}}}},
                   @budget

    :erlang.trace(owner, false, [:receive])
    :sys.get_state(owner, @budget)
    refute has_element?(view, @modal)

    release_worker(detection_worker, :release_detection)
    render_async(view, @budget)

    assert has_git_element?(view, "#{@panel} h2", "other")
    refute has_git_element?(view, @issues)
    refute has_git_element?(view, "#{@panel} .workbench-git-github-slug")
    refute has_element?(view, @modal)
    refute has_element?(view, "#flash-error")
  end

  defp assert_unavailable(conn, point, path, upstream_result) do
    test_pid = self()

    Seam.put(:github_runner, fn _node, candidate ->
      send(test_pid, {:detected, candidate})
      upstream_result
    end)

    view = mount_git!(conn, path, point)
    assert_receive {:detected, ^path}, @budget
    render_async(view, @budget)

    assert has_git_element?(view, "#{@panel} .workbench-git-eyebrow", "Source control")
    refute has_git_element?(view, @issues)
    refute has_element?(view, @modal)
    refute has_element?(view, "#flash-error")
  end

  defp filter_button(state), do: "#{@modal} button[phx-value-state='#{state}']"
end

defmodule EvoDashWeb.ProjectsWorkbenchIssuesLaunchTest do
  # The real core TaskRegistry resolves a global VCT and its runtime seam is
  # application-wide, so this test cannot run concurrently with other modules.
  use EvoDashWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchIssuesTest.Harness

  alias EvoDash.Test.Seam
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.WorkbenchTestClient, as: WorkbenchClient
  alias EvoGit.TaskRegistry
  alias Phoenix.Socket.Message

  @budget 30_000
  @modal "#github-issues-modal"
  @fix "#{@modal} button[phx-value-number='42']"
  @picker "#task-llm-selection"
  @issues "template#workbench-git-portal[data-phx-portal='#workbench-git'] #workbench-git-github-issues"
  @markdown "# GitHub Issue #42: Fix the thing\n\nBody text"
  @objective "Fix Fix the thing\n\n" <> @markdown
  @spec_selection %{
    "provider_profile_id" => "account-a",
    "model" => "claude-opus-5",
    "reasoning_effort" => "low"
  }

  setup %{conn: conn} do
    {conn, tmp_dir} = setup_fixture(conn)
    write_model_config!()
    use_test_config_in_registry!()

    test_pid = self()
    Seam.put(:github_issues_runner, fn _node, _path, _opts -> {:ok, [issue()]} end)

    Seam.put(:github_issue_markdown_runner, fn _node, checkout, number ->
      send(test_pid, {:fix_markdown, checkout, number})
      {:ok, @markdown}
    end)

    {:ok, conn: conn, tmp_dir: tmp_dir}
  end

  test "Fix admits the selected workspace rather than its GitHub checkout", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    # An accidental repository launch also stops before agent dispatch: this
    # checkout has .git but no HEAD. Workspace runs need the runtime guard below.
    {path, point} = create_workspace!(tmp_dir, Path.basename(tmp_dir), commit?: false)

    on_exit(fn ->
      EvoGit.VCT.delete_workspace(point)
      EvoGit.VCT.forget(path)
    end)

    stub_workspace_runtime!()
    assert {:ok, physical} = EvoGit.VCT.physical_path(point)
    destination = "/projects?" <> URI.encode_query(project: point, wb_task: "1")

    launch = %{
      model_selection: Project.load_model_selection(node()),
      model_selection_scope: {nil, node()},
      model_selection_ready?: true,
      selected_model_spec: @spec_selection
    }

    view = mount_git!(conn, path, point, %{"launch" => launch})
    open_issues(view)
    await_element(view, @fix, "Fix")
    view |> element(@fix) |> render_click()

    assert_receive {:fix_markdown, ^path, 42}, @budget
    id = launched_task_id!(assert_redirect(view, destination, @budget))

    objective = @objective
    assert_receive {:fix_workspace_run, ^objective, ^physical, worker}, @budget
    release_worker(worker, :finish_fix)
    {task, opts} = fix_task!(id)
    assert opts[:path] == physical
    refute opts[:path] in [point, path]
    assert_model_options(task, opts, @spec_selection)

    {:ok, next_view, _html} = live(conn, destination)
    render_async(next_view, @budget)
    assert has_element?(next_view, "#dashboard-root[data-task-draft-scope='#{point}']")
    assert has_element?(next_view, "#task-launch-button")
    refute has_element?(next_view, @modal)
  end

  for {variant, expected} <- [
        {"an explicit model and reasoning choice", @spec_selection},
        {"Auto by rules after an explicit choice", %{}}
      ] do
    @tag expected_spec: expected
    test "Fix uses #{variant} from the routed model picker", %{
      conn: conn,
      tmp_dir: tmp_dir,
      expected_spec: expected
    } do
      assert :ok = EvoGit.CustomAgents.save_model_selection_script(~s("account-a"))
      path = Path.join(tmp_dir, "checkout")
      destination = "/projects?" <> URI.encode_query(project: path, wb_task: "1")

      # A resolvable checkout URL is canonicalized to a workspace, whose task
      # composer has no Git dock. Let the raw-path composer settle first, then
      # create the checkout without a HEAD so Fix cannot dispatch an agent.
      {page, shell} = WorkbenchClient.mount(conn, destination)
      auto = ~s(#{@picker}-provider-list button[phx-value-provider_profile_id=""])
      opus = ~s(#{@picker} button[phx-value-model="claude-opus-5"])
      low = ~s(#{@picker} button[phx-value-reasoning_effort="0"])
      rendered_control!(page, auto <> ":not([disabled])")
      create_checkout!(path, commit?: false)

      WorkbenchClient.bind_shell(page, shell)

      assert [_] =
               Floki.find(Floki.parse_fragment!(WorkbenchClient.render(shell)), "#workbench-git")

      click_control(page, opus)
      rendered_control!(page, opus <> ~s([aria-selected="true"]))
      rendered_control!(page, low <> ~s([aria-pressed="false"]))
      click_control(page, low)
      rendered_control!(page, low <> ~s([aria-pressed="true"]))

      if expected == %{} do
        click_control(page, auto)
        rendered_control!(page, auto <> ~s([aria-selected="true"]))
      end

      footer = rendered_control!(page, @issues <> ~s([phx-hook="WorkbenchGitHub"]))
      assert ["#" <> target] = Floki.attribute(footer, "data-github-push-target")
      # The client's HTML snapshots omit the browser-injected component IDs.
      assert {:ok, components} = Phoenix.LiveView.Debug.live_components(page.pid)
      assert [%{cid: cid}] = Enum.filter(components, &(&1.id == target))
      component_event(page, cid, "hook", "open_github_issues", %{})

      click_control(page, @fix <> ":not([disabled])")
      assert_receive {:fix_markdown, ^path, 42}, @budget

      topic = page.topic
      assert_receive %Message{topic: ^topic, event: "live_redirect", payload: payload}, @budget
      id = launched_task_id!(Phoenix.LiveView.Utils.verify_flash(@endpoint, payload.flash))
      assert payload.to == destination
      {task, opts} = fix_task!(id)
      assert opts[:path] == path
      assert_model_options(task, opts, expected)
    end
  end

  defp rendered_control!(page, selector) do
    html =
      WorkbenchClient.await_html(page, selector, fn html ->
        Floki.find(Floki.parse_fragment!(html), selector) != []
      end)

    assert [control] = html |> Floki.parse_fragment!() |> Floki.find(selector)
    control
  end

  defp click_control(page, selector) do
    {_tag, attrs, _children} = control = rendered_control!(page, selector)
    assert [event] = Floki.attribute(control, "phx-click")
    values = for {"phx-value-" <> key, value} <- attrs, into: %{}, do: {key, value}

    case Floki.attribute(control, "phx-target") do
      [] -> WorkbenchClient.event(page, event, values)
      [cid] -> component_event(page, String.to_integer(cid), "click", event, values)
    end
  end

  defp component_event(page, cid, type, event, values) do
    WorkbenchClient.request(page, "event", %{
      "type" => type,
      "event" => event,
      "value" => values,
      "cid" => cid
    })
  end

  defp launched_task_id!(flash) do
    assert [id] =
             Regex.run(~r/task started with ID: ([a-f0-9]{16})/, flash["info"],
               capture: :all_but_first
             )

    on_exit(fn -> TaskRegistry.delete_task(id) end)
    id
  end

  defp fix_task!(id) do
    assert %{type: :evolve, status: :failed} = task = await_terminal_task(id)
    opts = Map.new(task.opts)
    assert opts[:mode] == "simple"
    assert opts[:objective] == @objective
    {task, opts}
  end

  defp assert_model_options(task, opts, expected) do
    refute option_present?(opts, :model_id)

    if expected == %{} do
      refute option_present?(opts, :model_spec)
      refute option_present?(opts, :model_id_locked)
      assert task.model_id == nil
    else
      assert (opts[:model_spec] || opts["model_spec"]) == expected
      assert (opts[:model_id_locked] || opts["model_id_locked"]) == true
    end
  end

  defp option_present?(opts, key),
    do: Map.has_key?(opts, key) or Map.has_key?(opts, Atom.to_string(key))

  defp await_terminal_task(id) do
    deadline = System.monotonic_time(:millisecond) + @budget
    await_terminal_task(id, deadline)
  end

  defp await_terminal_task(id, deadline) do
    task = TaskRegistry.get_task(id)

    cond do
      match?(%{status: status} when status in [:failed, :completed, :cancelled], task) ->
        task

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Fix task never settled: #{inspect(task)}")

      true ->
        Process.sleep(2)
        await_terminal_task(id, deadline)
    end
  end

  defp stub_workspace_runtime! do
    previous = Application.fetch_env(:evo_git, :workspace_run_fun)
    test_pid = self()

    on_exit(fn ->
      case previous do
        {:ok, fun} -> Application.put_env(:evo_git, :workspace_run_fun, fun)
        :error -> Application.delete_env(:evo_git, :workspace_run_fun)
      end
    end)

    Application.put_env(:evo_git, :workspace_run_fun, fn objective, opts ->
      send(test_pid, {:fix_workspace_run, objective, opts[:repo_path], self()})
      wait_for_release(test_pid, :finish_fix)
      {:error, :test_blocks_agent_dispatch}
    end)
  end

  defp use_test_config_in_registry! do
    registry = Process.whereis(TaskRegistry)
    config_dir = Process.get(:evogit_config_dir)
    assert is_binary(config_dir)
    {:dictionary, dictionary} = Process.info(registry, :dictionary)
    previous = Keyword.fetch(dictionary, :evogit_config_dir)

    :sys.replace_state(registry, fn state ->
      Process.put(:evogit_config_dir, config_dir)
      state
    end)

    on_exit(fn ->
      :sys.replace_state(registry, fn state ->
        case previous do
          {:ok, dir} -> Process.put(:evogit_config_dir, dir)
          :error -> Process.delete(:evogit_config_dir)
        end

        state
      end)
    end)
  end

  defp write_model_config! do
    File.write!(EvoGit.Config.config_path(), """
    [llm]
    default_provider_profile = "account-a"

    [[llm.providers]]
    id = "account-a"
    name = "Test account"
    provider = "anthropic"
    api_key_env_var = "EVOGIT_PROJECTS_TEST_API_KEY"
    default_model = "claude-sonnet-5"

    [[llm.providers.models]]
    model = "claude-sonnet-5"
    reasoning_efforts = ["low", "high"]
    default_reasoning_effort = "low"

    [[llm.providers.models]]
    model = "claude-opus-5"
    reasoning_efforts = ["low", "high"]
    default_reasoning_effort = "high"
    """)
  end
end
