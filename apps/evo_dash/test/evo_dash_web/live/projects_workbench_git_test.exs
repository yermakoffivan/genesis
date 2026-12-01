# Mounted Source Control suite for the workbench project overview.
#
# The right dock's Source Control pane is server-scoped to `workbench_git_project`
# — the active project's OS path — so this suite mounts a REAL local Git
# repository by path (`?project=<abs path>`, deliberately NOT registered in the
# VCT: an unregistered path still renders the project overview) and pins that
# the rendered controls fetch REAL Git data: the commit rows come from
# `ProjectGit.commits/4` and the working-tree diff from `ProjectGit.diff/3`,
# published into the central canvas through the portal that declares the
# shell's unique diff host.
#
# The pane's open/closed state is CLIENT-owned (the `Workbench` hook toggles it
# and `#workbench-git-toggle` carries no `phx-click`), so the server markup is
# driven through the pane's own server-side controls: the Changes file rows
# (`git_file`) and the Commits section button (`git_section`).
#
# `LiveViewTest` pins SERVER markup: the portal template is asserted where the
# server renders it, not after the browser moves it into the host container.
defmodule EvoDashWeb.ProjectsWorkbenchGitTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  @poll_ms 2
  @async_wait_budget_ms 30_000

  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("evogit_workbench_git_config")
    EvoGit.Config.VersionState.complete_onboarding()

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

    sha = dir |> git!(~w(rev-parse HEAD)) |> String.trim()
    # The working-tree edit the Changes view must render.
    File.write!(Path.join(dir, "notes.txt"), "edited source note\n")

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), project: dir, sha: sha}
  end

  test "rendered Source Control controls fetch real commits and a working-tree diff",
       %{conn: conn, project: project, sha: sha} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: project}}")

    wait_for(view, fn ->
      has_element?(view, "#workbench-project-overview[data-overview-kind=project]")
    end)

    # The pane exists only for a real OS-path project (its open state is the
    # browser's, so the server markup is present either way).
    assert has_element?(view, "#workbench-git-toggle")
    assert has_element?(view, "#workbench-git-diff-host")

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

    wait_for(view, fn -> has_element?(view, "#workbench-git-diff code[data-diff-type]") end)

    html = view |> element("#workbench-git-diff") |> render()

    assert html =~ "committed source note"
    assert html =~ "edited source note"
    assert html =~ ~s(data-diff-type="deletion")
    assert html =~ ~s(data-diff-type="addition")

    assert has_element?(
             view,
             "template#workbench-git-diff-portal[data-phx-portal='#workbench-git-diff-host']"
           )

    # The Commits section fetches the real commit history.
    view |> element("#workbench-git button[phx-value-section='commits']") |> render_click()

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
