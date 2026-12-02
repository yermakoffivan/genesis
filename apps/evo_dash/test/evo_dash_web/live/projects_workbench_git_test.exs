# The Projects dashboard selects workspace points, not individual checkouts.
# Supply a real local checkout to the shared shell just as a checkout-scoped
# page does, and exercise the Git component through that shell's controls.
# The browser owns opening the dock and moving the diff portal, so LiveViewTest
# drives the equivalent refresh event and asserts the server-side markup.
defmodule EvoDashWeb.ProjectsWorkbenchGitTest.Host do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok, assign(socket, scope: Map.fetch!(session, "scope"))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%!-- The root layout seeds the shell from the page's SSR scope. Here the
         checkout does not change; nest the real shell to obtain a test handle
         and keep the Git component on this page, as in the routed layout. --%>
    {live_render(@socket, EvoDashWeb.WorkbenchShell,
      id: "workbench-shell",
      session: %{"route_scope" => @scope}
    )}
    <EvoDashWeb.Layouts.app
      flash={@flash}
      current_page={@scope.current_page}
      workbench_project={@scope.workbench_project}
      workbench_git_project={@scope.workbench_git_project}
    >
      <p>Checkout-scoped view</p>
    </EvoDashWeb.Layouts.app>
    """
  end
end

defmodule EvoDashWeb.ProjectsWorkbenchGitTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectsWorkbenchGitTest.Host

  @poll_ms 2
  @async_wait_budget_ms 30_000

  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("evogit_workbench_git_config")
    EvoGit.Config.VersionState.complete_onboarding()

    # `EvoDash.ProjectGit` reads Git only for a REGISTERED project
    # (`verify_repository/2` answers `:project_unavailable` otherwise), so the
    # fixture repository is linked in this test's private registry.
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_workbench_git_vct")

    # A per-test-unique repository with one commit and an UNCOMMITTED edit, so
    # the pane has both a real commit history and a real working-tree diff.
    dir =
      Path.join(
        System.tmp_dir!(),
        "evogit_workbench_git-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)

    git!(dir, ~w(init --template= -b main))

    File.write!(Path.join(dir, "notes.txt"), "committed source note\n")
    git!(dir, ~w(add notes.txt))

    git!(
      dir,
      ~w(-c user.name=Workbench -c user.email=workbench@example.invalid
         -c core.hooksPath=.git/hooks commit --no-gpg-sign -m first)
    )

    assert {:ok, link} = EvoGit.VCT.link(dir, name: Path.basename(dir))

    assert {:ok, workspace} =
             EvoDash.NodeContext.create_workspace(
               node(),
               Path.basename(dir),
               nil,
               [%{"path" => dir, "point" => link.point}],
               []
             )

    EvoDash.Test.Seam.put(:github_runner, fn _, _ -> {:error, :no_github_upstream} end)

    sha = dir |> git!(~w(rev-parse HEAD)) |> String.trim()
    # The working-tree edit the Changes view must render.
    File.write!(Path.join(dir, "notes.txt"), "edited source note\n")

    scope = %{
      current_page: :dashboard,
      workbench_project: workspace.point,
      workbench_git_project: dir
    }

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), scope: scope, sha: sha}
  end

  test "the shell top bar has only History and local Git outside the tab rail",
       %{conn: conn, scope: scope} do
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"scope" => scope})
    assert shell = find_live_child(view, "workbench-shell")

    # Apart from tab navigation, the shell header offers exactly History and
    # local Git. GitHub Issues is not a top-bar control, nor is Recent workspaces.
    topbar =
      shell
      |> render()
      |> Floki.parse_document!()
      |> Floki.find("header.workbench-top")
      |> Floki.filter_out(".workbench-tab-rail")

    controls = Floki.find(topbar, "a, button, summary")
    # Check the count as well: an unexpected control might not have an id.
    assert length(controls) == 2

    assert controls |> Floki.attribute("id") |> Enum.sort() ==
             ["workbench-git-toggle", "workbench-history-toggle"]
  end

  test "rendered Source Control controls fetch real commits and a working-tree diff",
       %{conn: conn, scope: scope, sha: sha} do
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"scope" => scope})
    assert shell = find_live_child(view, "workbench-shell")

    assert has_element?(
             shell,
             "#workbench-git-toggle[aria-controls=workbench-git][aria-expanded=false]"
           )

    assert has_element?(shell, "#workbench-git[hidden]")
    assert has_element?(shell, "#workbench-git-diff-host")
    assert [_] = git_nodes(view, "#workbench-git-content.workbench-git-content")

    # LiveViewTest does not teleport the Git portal. Dispatch the refresh,
    # file and section events from the rendered page-owned controls.
    click_git_control(view, "#workbench-git-refresh", "git_refresh")

    file = ~s(#workbench-git-changes [data-workbench-git-file][title="notes.txt"])
    wait_for(fn -> git_nodes(view, file) != [] end)
    click_git_control(view, file, "git_file", ["index"])

    diff_portal = "template#workbench-git-diff-portal[data-phx-portal='#workbench-git-diff-host']"
    wait_for(fn -> git_nodes(view, "#{diff_portal} [data-diff-type='addition']") != [] end)

    assert [preview] = git_nodes(view, "#{diff_portal} #workbench-git-diff")

    assert Floki.text(Floki.find(preview, "[data-diff-type='deletion']")) =~
             "committed source note"

    assert Floki.text(Floki.find(preview, "[data-diff-type='addition']")) =~ "edited source note"

    click_git_control(
      view,
      "#workbench-git-content button[phx-value-section='commits']",
      "git_section",
      ["section"]
    )

    row = ~s(#workbench-git-history [phx-value-sha="#{sha}"])
    wait_for(fn -> git_nodes(view, row) != [] end)
  end

  defp git_nodes(view, selector) do
    view
    |> element("template#workbench-git-portal[data-phx-portal='#workbench-git']")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
  end

  defp click_git_control(view, selector, event, value_keys \\ []) do
    assert [control] = git_nodes(view, selector)
    assert [^event] = Floki.attribute(control, "phx-click")
    assert [target] = Floki.attribute(control, "phx-target")

    values =
      Map.new(value_keys, fn key ->
        assert [value] = Floki.attribute(control, "phx-value-#{key}")
        {key, value}
      end)

    view |> with_target(target) |> render_click(event, values)
  end

  # `System.cmd/3` under the resolved Git executable: asserts a zero exit status
  # and returns the captured stdout (the repo fixture convention used by
  # `review_test_helper.exs`).
  defp git!(dir, args) do
    {output, status} =
      System.cmd(EvoGit.Executable.resolve("git"), args, cd: dir, stderr_to_stdout: true)

    assert status == 0,
           "git #{inspect(args)} in #{inspect(dir)} failed with exit status #{status}:\n#{output}"

    output
  end

  defp wait_for(fun) do
    do_wait_for(fun, System.monotonic_time(:millisecond) + @async_wait_budget_ms)
  end

  defp do_wait_for(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        assert fun.()

      true ->
        Process.sleep(@poll_ms)
        do_wait_for(fun, deadline)
    end
  end
end
