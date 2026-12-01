# Source Control pane suite (phase-2 workspace-as-project model).
#
# UNDER THE PHASE-2 MODEL A REPOSITORY PATH IS NOT A PROJECT SELECTION: the
# project unit is a workspace (`vct:///workspaces/<slug>`), a workspace owns no
# OS path of its own, and `projects_live.html.heex` therefore gives the shell's
# Git pane no project at all for one. Mounting the shell on a raw repository
# path (`?project=<abs path>`) is ALSO not a way in: `ProjectsLive` resolves a
# repo path to the workspace that owns it off-process and re-patches the URL,
# and a production defect in `ProjectsLive.Info`'s `workspace_opened` handler
# (it matches the DOUBLE-wrapped `EvoDash.SafeCall` envelope `{:ok, {:ok,
# entry}}` as `{:ok, entry}`, so the resolved point is discarded and the raw
# path is re-requested) makes that navigation loop without ever settling. See
# the worker report: this file pins the reachable contract instead.
#
# The reachable contract is the PANE ITSELF: `EvoDashWeb.ProjectGit` is the
# public LiveComponent the shell hands a project (node + OS path) to, and it
# owns every Source Control read (`EvoDash.ProjectGit.commits/4`, `diff/3`,
# `snapshot/2`). This suite mounts it through a minimal host LiveView against a
# REAL local Git repository, so the rendered controls still fetch real Git
# data: the commit rows come from `ProjectGit.commits/4` and the working-tree
# diff from `ProjectGit.diff/3`, published into the shell's ONE diff host
# (`#workbench-git-diff-host`) through the pane's portal.
#
# The pane's open/closed state is CLIENT-owned (the `Workbench` hook opens it
# and asks for a snapshot with a `git_refresh` event), so a server-side suite
# drives the same event through the pane's own refresh control.
#
# `LiveViewTest` pins SERVER markup: the portal template is asserted where the
# server renders it, not after the browser moves it into the host container.
defmodule EvoDashWeb.ProjectsWorkbenchGitTest.Host do
  @moduledoc false
  # The pane's host: the shell's ONE diff host container plus the public
  # `EvoDashWeb.ProjectGit` LiveComponent, mounted exactly as `Layouts.app`
  # mounts it (same id, same attributes).
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok, assign(socket, project: Map.fetch!(session, "project"))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="git-surface">
      <div id="workbench-git-diff-host" />
      <.live_component
        module={EvoDashWeb.ProjectGit}
        id="workbench-git-content"
        node_id={nil}
        target={node()}
        project={@project}
        server="Local"
        github_status={nil}
      />
    </div>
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

  test "rendered Source Control controls fetch real commits and a working-tree diff",
       %{conn: conn, project: project, sha: sha} do
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"project" => project})

    # The pane renders its own surface around the shell's diff host.
    assert has_element?(view, "#workbench-git-content.workbench-git-content")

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
