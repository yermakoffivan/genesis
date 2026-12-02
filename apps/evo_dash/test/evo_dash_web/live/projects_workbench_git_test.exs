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
    {:ok, assign(socket, project: Map.fetch!(session, "project"))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <EvoDashWeb.Layouts.app
      flash={@flash}
      workbench_project={@project}
      workbench_git_project={@project}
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

    assert {:ok, _link} = EvoGit.VCT.link(dir, name: Path.basename(dir))

    sha = dir |> git!(~w(rev-parse HEAD)) |> String.trim()
    # The working-tree edit the Changes view must render.
    File.write!(Path.join(dir, "notes.txt"), "edited source note\n")

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), project: dir, sha: sha}
  end

  test "the shell top bar has only History and local Git outside the tab rail",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"project" => project})

    # Apart from tab navigation, the shell header offers exactly History and
    # local Git. GitHub Issues is not a top-bar control, nor is Recent Projects.
    topbar =
      view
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
       %{conn: conn, project: project, sha: sha} do
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"project" => project})

    assert has_element?(
             view,
             "#workbench-git-toggle[aria-controls=workbench-git][aria-expanded=false]"
           )

    assert has_element?(
             view,
             "#workbench-git[hidden] #workbench-git-content.workbench-git-content"
           )

    assert has_element?(view, "#workbench-git-diff-host")

    # The client hook asks for the FIRST snapshot when the panel opens; the
    # same event comes from the pane's own refresh control.
    view |> element("#workbench-git-refresh") |> render_click()

    # The real working-tree change of the fixture repository is listed.
    wait_for(view, fn ->
      has_element?(
        view,
        "#workbench-git-changes [data-workbench-git-file][title=\"notes.txt\"]"
      )
    end)

    # Opening the file row fetches its diff through `ProjectGit.diff/3` and
    # publishes it through the portal that declares the shell's ONE diff host.
    view |> element("#workbench-git-changes [data-workbench-git-file]") |> render_click()

    # The preview lives INSIDE the portal's `<template>`, whose content is not a
    # traversable element for `has_element?/2` (the browser moves it into the
    # host), so the diff facts are read from the SERVER render where the portal
    # is declared.
    wait_for(view, fn -> render(view) =~ ~s(data-diff-type="addition") end)

    html = render(view)

    assert html =~ "#workbench-git-diff"

    assert html =~ "committed source note"
    assert html =~ "edited source note"
    assert html =~ ~s(data-diff-type="deletion")
    assert html =~ ~s(data-diff-type="addition")

    assert has_element?(
             view,
             "template#workbench-git-diff-portal[data-phx-portal='#workbench-git-diff-host']"
           )

    # The Commits section fetches the real commit history.
    view
    |> element("#workbench-git-content button[phx-value-section='commits']")
    |> render_click()

    wait_for(view, fn -> has_element?(view, "[phx-value-sha=\"#{sha}\"]") end)

    assert has_element?(view, "#workbench-git-history [phx-value-sha=\"#{sha}\"]")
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

  defp wait_for(view, fun, budget \\ @async_wait_budget_ms) do
    do_wait_for(view, fun, System.monotonic_time(:millisecond) + budget)
  end

  defp do_wait_for(view, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        assert fun.()

      true ->
        Process.sleep(@poll_ms)
        do_wait_for(view, fun, deadline)
    end
  end
end
