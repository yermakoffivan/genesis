defmodule EvoDashWeb.ProjectsWorkbenchIssuesTest.Host do
  @moduledoc false
  use Phoenix.LiveView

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
    <EvoDashWeb.Layouts.app
      flash={@flash}
      workbench_project={@selection}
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
  @panel "#workbench-git"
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
    refresh_git(view)
    view
  end

  def refresh_git(view) do
    await_element(view, ".workbench-top #workbench-git-toggle", "Git")
    # The browser-owned toggle sends git_refresh, also bound to the refresh button.
    view |> element("#{@panel} #workbench-git-refresh") |> render_click()
  end

  def open_issues(view) do
    await_element(view, @issues, "Issues")

    # Exercise the hook route declared by the rendered footer, not a removed
    # top-bar button or an untargeted event to the parent view.
    html = view |> element(@issues) |> render() |> Floki.parse_fragment!()
    assert Floki.attribute(html, "phx-hook") == ["WorkbenchGitHub"]
    assert [target] = Floki.attribute(html, "data-github-push-target")
    assert has_element?(view, target)
    view |> with_target(target) |> render_hook("open_github_issues", %{})
  end

  def close_issues(view) do
    view |> element("#{@modal} button[phx-click='close_github_modal']") |> render_click()
  end

  def await_element(view, selector, text) do
    deadline = System.monotonic_time(:millisecond) + @budget
    await_element(view, selector, text, deadline)
  end

  defp await_element(view, selector, text, deadline) do
    cond do
      has_element?(view, selector, text) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        assert has_element?(view, selector, text)

      true ->
        Process.sleep(2)
        await_element(view, selector, text, deadline)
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
    File.mkdir_p!(path)
    File.write!(Path.join(path, "CONTEXT.md"), "# Test project\n")
    git!(path, ~w(init --template= -b main))

    if Keyword.get(opts, :commit?, true) do
      git!(path, ~w(-c user.name=Workbench -c user.email=workbench@example.invalid
                    -c core.hooksPath=.git/hooks commit --allow-empty --no-gpg-sign -m fixture))
    end

    assert {:ok, link} = EvoGit.VCT.link(path, name: name)
    members = [%{"path" => path, "point" => link.point}]
    assert {:ok, workspace} = NodeContext.create_workspace(node(), name, nil, members, [])
    {path, workspace.point}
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
  use EvoDashWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsWorkbenchIssuesTest.Harness

  alias EvoDash.Test.Seam

  @budget 30_000
  @panel "#workbench-git"
  @issues "#{@panel} #workbench-git-github-issues"
  @modal "#github-issues-modal"

  setup %{conn: conn} do
    {conn, tmp_dir} = setup_fixture(conn)
    EvoDash.Test.IsolatedVCT.isolate!()
    {path, point} = create_workspace!(tmp_dir, "widgets")
    {:ok, conn: conn, tmp_dir: tmp_dir, path: path, point: point}
  end

  test "the workspace overview without a checkout no longer offers Issues in the header", %{
    conn: conn,
    point: point
  } do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point}}")
    render_async(view, @budget)

    assert has_element?(view, ".workbench-top #workbench-history-toggle")
    refute has_element?(view, ".workbench-top #workbench-git-toggle")
    refute has_element?(view, ".workbench-top #workbench-recent")
    refute has_element?(view, ".workbench-top", "GitHub Issues")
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
    await_element(view, @issues, "Issues")
    await_element(view, "#{@panel} .workbench-git-summary [title='origin/main']", "origin/main")

    html = render(view) |> Floki.parse_fragment!()

    assert html |> Floki.find(".workbench-top > button") |> Floki.attribute("id") |> Enum.sort() ==
             ["workbench-git-toggle", "workbench-history-toggle"]

    assert Floki.find(html, ".workbench-top #workbench-top-actions") == []
    assert Floki.find(html, ".workbench-top [phx-click='open_github_issues']") == []
    refute has_element?(view, ".workbench-top", "Recent projects")
    refute has_element?(view, ".workbench-top", "GitHub Issues")
    refute has_element?(view, ".workbench-top #workbench-git-github-issues")
    refute has_element?(view, "#workbench-github-button")

    assert has_element?(view, "#{@panel} .workbench-git-eyebrow", "Source control")
    assert has_element?(view, "#{@panel} .workbench-git-branchbar button", "main")
    assert has_element?(view, "#{@panel} .workbench-git-github-slug", "acme/widgets")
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
    assert has_element?(view, @issues)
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
    Seam.put(:github_issues_runner, fn _node, _path, _opts ->
      {:error, {:gh, 1, "gh auth login required"}}
    end)

    view = mount_git!(conn, path, point)
    open_issues(view)
    await_element(view, "#{@modal} [role='alert']", "gh auth login required")
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#{@modal} .loading.loading-spinner")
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
    await_element(view, "#{@panel} .workbench-git-github-slug", "acme/widgets")
    open_issues(view)
    assert_receive {:fetching_for, ^path, issue_worker}, @budget

    view |> element("button", "Switch checkout") |> render_click()
    refresh_git(view)

    assert_receive {:detected, ^other_path, detection_worker}, @budget
    refute has_element?(view, @issues)
    refute has_element?(view, @modal)

    release_worker(issue_worker, :release_issues)
    release_worker(detection_worker, :release_detection)
    render_async(view, @budget)

    assert has_element?(view, "#{@panel} h2", "other")
    refute has_element?(view, @issues)
    refute has_element?(view, "#{@panel} .workbench-git-github-slug")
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

    assert has_element?(view, "#{@panel} .workbench-git-eyebrow", "Source control")
    refute has_element?(view, @issues)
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
  alias EvoGit.TaskRegistry

  @budget 30_000
  @modal "#github-issues-modal"
  @fix "#{@modal} button[phx-value-number='42']"
  @spec_selection %{
    "provider_profile_id" => "account-a",
    "model" => "claude-opus-5",
    "reasoning_effort" => "low"
  }

  test "Fix admits the selected workspace and preserves the locked spec or Auto", %{conn: conn} do
    {conn, tmp_dir} = setup_fixture(conn)
    # An accidental repository launch also stops before agent dispatch: this
    # checkout has .git but no HEAD. Workspace runs need the runtime guard below.
    {path, point} = create_workspace!(tmp_dir, Path.basename(tmp_dir), commit?: false)

    on_exit(fn ->
      EvoGit.VCT.delete_workspace(point)
      EvoGit.VCT.forget(path)
    end)

    write_model_config!()
    use_test_config_in_registry!()
    stub_workspace_runtime!()

    markdown = "# GitHub Issue #42: Fix the thing\n\nBody text"
    objective = "Fix Fix the thing\n\n" <> markdown
    assert {:ok, physical} = EvoGit.VCT.physical_path(point)
    destination = "/projects?" <> URI.encode_query(project: point, wb_task: "1")

    test_pid = self()
    Seam.put(:github_issues_runner, fn _node, _path, _opts -> {:ok, [issue()]} end)

    Seam.put(:github_issue_markdown_runner, fn _node, checkout, number ->
      send(test_pid, {:fix_markdown, checkout, number})
      {:ok, markdown}
    end)

    for selection <- [@spec_selection, %{}] do
      launch = %{
        model_selection: Project.load_model_selection(node(), true),
        model_selection_scope: {nil, node()},
        model_selection_ready?: true,
        selected_model_spec: selection
      }

      view = mount_git!(conn, path, point, %{"launch" => launch})
      open_issues(view)
      await_element(view, @fix, "Fix")
      view |> element(@fix) |> render_click()

      assert_receive {:fix_markdown, ^path, 42}, @budget
      flash = assert_redirect(view, destination, @budget)

      assert [id] =
               Regex.run(~r/task started with ID: ([a-f0-9]{16})/, flash["info"],
                 capture: :all_but_first
               )

      on_exit(fn -> TaskRegistry.delete_task(id) end)

      assert_receive {:fix_workspace_run, ^objective, ^physical, worker}, @budget
      release_worker(worker, :finish_fix)
      assert %{type: :evolve, status: :failed} = task = await_terminal_task(id)

      # The workspace point governs admission; neither the point nor the GitHub
      # checkout survives as :path in the persisted task options.
      opts = Map.new(task.opts)
      assert opts[:path] == physical
      refute opts[:path] in [point, path]
      assert opts[:mode] == "simple"
      assert opts[:objective] == objective
      refute option_present?(opts, :model_id)

      if selection == %{} do
        refute option_present?(opts, :model_spec)
        refute option_present?(opts, :model_id_locked)
        assert task.model_id == nil
      else
        assert (opts[:model_spec] || opts["model_spec"]) == selection
        assert (opts[:model_id_locked] || opts["model_id_locked"]) == true
      end

      {:ok, next_view, _html} = live(conn, destination)
      refute has_element?(next_view, @modal)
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
