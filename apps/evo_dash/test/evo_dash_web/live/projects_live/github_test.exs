defmodule EvoDashWeb.ProjectsLive.GitHubTest do
  @moduledoc """
  Pure, async unit tests for `EvoDashWeb.ProjectsLive.GitHub`: the idle
  issue-list shape, the usable-node predicate and the issue display title.

  Mounted coverage of the Source Control Issues entry point is in
  `EvoDashWeb.ProjectsLive.GitHubPageTest` below.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.GitHub

  describe "idle_issues/0" do
    test "is the exact closed-modal default (status :idle, filter open, no issues)" do
      assert GitHub.idle_issues() == %{
               status: :idle,
               error: nil,
               state_filter: "open",
               issues: []
             }
    end
  end

  describe "usable_node?/1" do
    test "local with the resolved local identity is usable" do
      assert GitHub.usable_node?(%{current_node_id: nil, current_node: node()})
      # The local identity is carried by `current_node` alone.
      assert GitHub.usable_node?(%{current_node: node()})
    end

    test "local with an unresolved current_node is not usable" do
      refute GitHub.usable_node?(%{current_node_id: nil, current_node: nil})
    end

    test "a resolved remote target is usable only while the connection gate is closed" do
      remote = %{
        current_node_id: "server-1",
        current_node: :genesis@remote,
        gate_active?: false
      }

      assert GitHub.usable_node?(remote)
      refute GitHub.usable_node?(%{remote | gate_active?: true})
    end

    test "a selected-but-disconnected target resolves to the LOCAL node and is not usable" do
      # `remote?` alone is never the answer: in this pending context the target
      # resolves to node() while current_node_id is still set.
      refute GitHub.usable_node?(%{current_node_id: "server-1", current_node: node()})

      refute GitHub.usable_node?(%{
               current_node_id: "server-1",
               current_node: node(),
               gate_active?: false
             })
    end

    test "non-map and partial input is not usable" do
      refute GitHub.usable_node?(nil)
      refute GitHub.usable_node?(:local)
      refute GitHub.usable_node?(%{})
      refute GitHub.usable_node?(%{current_node_id: nil})
    end
  end

  describe "issue_title/2" do
    test "a normal title is used verbatim" do
      assert GitHub.issue_title(%{title: "Fix the thing"}, 42) == "Fix the thing"
    end

    test "a nil, empty, whitespace-only or missing title falls back to the issue number" do
      for title <- [nil, "", "   ", "\n\t"] do
        assert GitHub.issue_title(%{title: title}, 7) == "GitHub issue #7"
      end

      assert GitHub.issue_title(%{}, 8) == "GitHub issue #8"
      assert GitHub.issue_title(%{title: nil}, 9) == "GitHub issue #9"
    end

    test "non-map input and non-binary titles fall back to the issue number" do
      assert GitHub.issue_title(nil, 9) == "GitHub issue #9"
      assert GitHub.issue_title("Fix the thing", 10) == "GitHub issue #10"
      assert GitHub.issue_title(%{title: 42}, 11) == "GitHub issue #11"
    end
  end
end

defmodule EvoDashWeb.ProjectsLive.GitHubPageTest do
  @moduledoc """
  Source Control's GitHub lifecycle on the routed `/tasks` page. Focused task
  URLs select real checkouts, and live patches exercise checkout changes in
  the same GitHub owner. The page owns the Git portal and Issues modal; the
  detached WorkbenchShell supplies the portal's persistent dock.
  """

  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.Test.{ConfigDir, IsolatedVCT, Seam}
  alias EvoGit.TaskInfo

  @git_portal "template#workbench-git-portal[data-phx-portal='#workbench-git']"
  @git_pane "#{@git_portal} #workbench-git-content"
  @repo_label "#{@git_pane} .workbench-git-github-slug"
  @issues_button "#{@git_pane} #workbench-git-github-issues"
  @modal "#github-issues-modal"
  @async_wait_budget_ms 30_000
  @poll_interval_ms 5
  @runner_reply_timeout_ms 30_000

  setup %{conn: conn} do
    root = ConfigDir.isolate!("evogit_dashboard_github_test_config")
    IsolatedVCT.isolate!()
    EvoGit.Config.VersionState.complete_onboarding()
    {:ok, conn: Plug.Test.init_test_session(conn, %{}), tmp_dir: Path.join(root, "checkouts")}
  end

  describe "selection changes in Source Control" do
    test "a selection change clears the resolved owner/repo and switching back re-resolves it",
         %{conn: conn, tmp_dir: root} do
      first = seed_checkout!(root, "first")
      second = seed_checkout!(root, "second")
      first_task = seed_scoped_task!(first)
      second_task = seed_scoped_task!(second)

      # Park each detection so we can read the footer before any result lands.
      put_github_seams(github_runner: answering_upstream_runner())
      view = mount_task!(conn, first_task)

      first_pid = await_upstream_started(view, first)
      answer_upstream(first_pid, "acme", "widgets")
      await_rendered(view, @repo_label, "acme/widgets")

      patch_checkout(view, second_task, second)
      second_pid = await_upstream_started(view, second)
      refute rendered?(view, @issues_button)
      refute rendered?(view, @repo_label, "acme/widgets")

      answer_upstream(second_pid, "beta", "gadgets")
      await_rendered(view, @repo_label, "beta/gadgets")

      patch_checkout(view, first_task, first)
      back_pid = await_upstream_started(view, first)
      refute rendered?(view, @issues_button)
      refute rendered?(view, @repo_label, "beta/gadgets")

      answer_upstream(back_pid, "acme", "widgets")
      await_rendered(view, @repo_label, "acme/widgets")
    end

    test "re-activating the same selection keeps the resolved owner/repo and asks the runner once",
         %{conn: conn, tmp_dir: root} do
      repo = seed_checkout!(root, "same")
      first_task = seed_scoped_task!(repo)
      second_task = seed_scoped_task!(repo)
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_upstream_called, path})
          {:ok, github_upstream_result()}
        end
      )

      view = mount_task!(conn, first_task)
      await_rendered(view, @repo_label, "acme/widgets")
      assert_receive {:github_upstream_called, ^repo}, @async_wait_budget_ms

      # Change the focused task, but not the checkout. Wait for the new task's
      # checkout to settle before asserting that the resolved status is reused.
      patch_checkout(view, second_task, repo)
      render_async(view, @async_wait_budget_ms)
      assert rendered?(view, @repo_label, "acme/widgets")
      refute_received {:github_upstream_called, _path}
    end

    test "a successful stale upstream result cannot replace the settled checkout's repository", %{
      conn: conn,
      tmp_dir: root
    } do
      stale = seed_checkout!(root, "stale")
      current = seed_checkout!(root, "current")
      stale_task = seed_scoped_task!(stale)
      current_task = seed_scoped_task!(current)

      put_github_seams(github_runner: answering_upstream_runner())
      view = mount_task!(conn, stale_task)
      stale_pid = await_upstream_started(view, stale)

      patch_checkout(view, current_task, current)
      current_pid = await_upstream_started(view, current)
      answer_upstream(current_pid, "beta", "gadgets")
      await_rendered(view, @repo_label, "beta/gadgets")

      # Only release the old checkout after the new repository is visible.
      # Trace the successful result reaching the view, not just the worker exit.
      view_pid = view.pid
      assert 1 = :erlang.trace(view_pid, true, [:receive])

      try do
        answer_upstream(stale_pid, "acme", "widgets")
        local = node()

        assert_receive {:trace, ^view_pid, :receive,
                        {:phoenix, :async_result,
                         {:start, {_, _, {:github_status_result, ^stale, ^local, scope}, result}}}},
                       @async_wait_budget_ms

        assert {:ok,
                {:github_request, ^scope,
                 {:ok, %{gh_available: true, owner: "acme", repo: "widgets"}}}} =
                 result
      after
        :erlang.trace(view_pid, false, [:receive])
      end

      # Wait for the handler to return before rendering so any footer update
      # it enqueued on the same view is also visible to the assertion.
      _ = :sys.get_state(view_pid, @async_wait_budget_ms)
      refute rendered?(view, @repo_label, "acme/widgets")
      assert rendered?(view, @repo_label, "beta/gadgets")
      assert rendered?(view, @issues_button, "Issues")
    end
  end

  describe "the Source Control Issues modal on /tasks" do
    setup %{conn: conn, tmp_dir: root} do
      repo = seed_checkout!(root, "task-checkout")
      {:ok, conn: conn, repo: repo, task: seed_scoped_task!(repo)}
    end

    test "the Git footer opens the modal and lists issues for the task's checkout", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      test_pid = self()

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn node, checkout, opts ->
          send(test_pid, {:issues_fetched, node, checkout, opts})
          {:ok, [issue_fixture(42, "Fix the thing")]}
        end
      )

      view = mount_task!(conn, task)
      refute has_element?(view, @modal)

      open_issues(view)
      local = node()
      assert_receive {:issues_fetched, ^local, ^repo, [state: "open"]}, @async_wait_budget_ms
      await_rendered(view, @modal, "#42")
      assert has_element?(view, @modal, "Fix the thing")
    end

    test "closing the modal with its close control removes it", %{conn: conn, task: task} do
      put_github_seams(github_runner: ok_upstream_runner(), github_issues_runner: issues_runner())
      view = mount_task!(conn, task)
      open_issues(view)
      await_rendered(view, @modal, "#42")

      view |> element(~s(#{@modal} button[title="Close"])) |> render_click()

      refute has_element?(view, @modal)
    end

    test "Escape closes the modal", %{conn: conn, task: task} do
      put_github_seams(github_runner: ok_upstream_runner(), github_issues_runner: issues_runner())
      view = mount_task!(conn, task)
      open_issues(view)
      await_rendered(view, @modal, "#42")

      view |> element(@modal) |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, @modal)
    end

    test "the modal's own filter re-fetches the issues with the new state", %{
      conn: conn,
      task: task
    } do
      test_pid = self()

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, opts ->
          state = Keyword.fetch!(opts, :state)
          send(test_pid, {:issues_fetched, state})
          {:ok, [%{issue_fixture(1, "Issue for #{state}") | state: state}]}
        end
      )

      view = mount_task!(conn, task)
      open_issues(view)
      assert_receive {:issues_fetched, "open"}, @async_wait_budget_ms
      await_rendered(view, @modal, "Issue for open")

      view |> element(~s(#{@modal} button[phx-value-state="closed"])) |> render_click()

      assert_receive {:issues_fetched, "closed"}, @async_wait_budget_ms
      await_rendered(view, @modal, "Issue for closed")
      refute has_element?(view, @modal, "Issue for open")
    end
  end

  defp task_path(task), do: ~p"/tasks?#{[task: task]}"

  defp mount_task!(conn, task) do
    # The HTTP response includes the detached shell; the connected test view
    # below owns the portal, not its dock. Check that the real dock exists.
    conn = get(conn, task_path(task))
    document = conn |> html_response(200) |> Floki.parse_document!()
    assert [_dock] = Floki.find(document, "#workbench-shell #workbench-git")

    {:ok, view, _html} = live(conn)
    assert view.module == EvoDashWeb.TasksLive
    view
  end

  defp patch_checkout(view, task, checkout) do
    render_patch(view, task_path(task))

    # A missing footer is meaningful only after the new checkout's Git pane
    # mounts. Don't mistake the brief no-checkout state during the load for a
    # cleared GitHub result.
    await_rendered(
      view,
      ~s(#workbench-page[data-workbench-task="#{task}"] #{@git_pane} h2[title="#{checkout}"])
    )
  end

  defp open_issues(view) do
    await_rendered(view, @issues_button, "Issues")

    # LiveViewTest does not execute the hook. Follow the rendered footer's
    # actual target rather than dispatching the event to the page or top bar.
    assert [_footer] = footer = rendered_nodes(view, @issues_button)
    assert Floki.attribute(footer, "phx-hook") == ["WorkbenchGitHub"]
    assert Floki.attribute(footer, "phx-click") == []
    assert [target] = Floki.attribute(footer, "data-github-push-target")
    assert target == "#workbench-github-owner"
    assert has_element?(view, target)
    view |> with_target(target) |> render_hook("open_github_issues", %{})
  end

  # Git reads require a registered checkout; the runner seams intercept gh.
  defp seed_checkout!(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(path)
    {output, status} = System.cmd("git", ["init", "--quiet", path], stderr_to_stdout: true)
    assert status == 0, output
    assert {:ok, _link} = EvoGit.VCT.link(path, name: name)
    path
  end

  defp seed_scoped_task!(repo) do
    task = "github-panel-task-#{System.unique_integer([:positive])}"

    assert :ok =
             EvoGit.Store.put_task(%TaskInfo{
               id: task,
               type: :evolve,
               status: :completed,
               started_at: DateTime.utc_now(),
               project_path: repo,
               opts: [path: repo, objective: "Inspect #{task}"]
             })

    on_exit(fn -> EvoGit.Store.delete_task(task) end)
    task
  end

  defp put_github_seams(overrides) do
    defaults = [
      {:github_runner, fn _node, _path -> {:error, :no_github_upstream} end},
      {:github_issues_runner, fn _node, _path, _opts -> {:ok, []} end},
      {:github_issue_markdown_runner, fn _node, _path, _number -> {:error, :gh_not_available} end}
    ]

    Seam.put_all(Keyword.merge(defaults, overrides))
  end

  defp ok_upstream_runner do
    fn _node, _path -> {:ok, github_upstream_result()} end
  end

  defp github_upstream_result(overrides \\ %{}) do
    Map.merge(
      %{
        owner: "acme",
        repo: "widgets",
        gh_available: true,
        url: "https://github.com/acme/widgets"
      },
      overrides
    )
  end

  # A runner that parks every detection on a handshake, so a test can decide
  # EXACTLY when (and whether) a selection's answer lands — the deterministic
  # way to observe a clear/re-resolution instead of racing a fast stub.
  defp answering_upstream_runner do
    test_pid = self()

    fn _node, path ->
      send(test_pid, {:github_upstream_started, path, self()})

      receive do
        {:github_upstream_answer, owner, repo} ->
          {:ok, github_upstream_result(%{owner: owner, repo: repo})}
      after
        @runner_reply_timeout_ms -> {:error, :test_never_answered}
      end
    end
  end

  defp answer_upstream(pid, owner, repo), do: send(pid, {:github_upstream_answer, owner, repo})

  defp issues_runner do
    fn _node, _path, _opts -> {:ok, [issue_fixture(42, "Fix the thing")]} end
  end

  defp issue_fixture(number, title) do
    %{
      number: number,
      title: title,
      state: "open",
      labels: ["bug"],
      url: "https://github.com/acme/widgets/issues/#{number}",
      author: "octocat",
      created_at: "2026-08-01T10:00:00Z"
    }
  end

  # --- bounded waits (no sleeps) --------------------------------------------

  # Waits for the parked detection of `path`. A start for any OTHER path is a
  # genuine failure (the page resolved the wrong repository), so it is
  # asserted on instead of skipped.
  defp await_upstream_started(view, path) do
    receive do
      {:github_upstream_started, ^path, pid} ->
        pid

      {:github_upstream_started, other, _pid} ->
        flunk("expected the upstream check for #{path}, got #{other} — page: #{render(view)}")
    after
      @async_wait_budget_ms ->
        flunk("the upstream check for #{path} never started — page: #{render(view)}")
    end
  end

  # Floki sees the server-rendered contents even when Git is in a portal
  # template. LiveViewTest's browser-style CSS lookup does not traverse it.
  defp rendered_nodes(view, selector) do
    view |> render() |> Floki.parse_document!() |> Floki.find(selector)
  end

  defp rendered?(view, selector, text \\ nil) do
    Enum.any?(rendered_nodes(view, selector), fn node ->
      is_nil(text) or String.contains?(Floki.text(node), text)
    end)
  end

  defp await_rendered(view, selector, text \\ nil) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms
    await_rendered_until(view, selector, text, deadline)
  end

  defp await_rendered_until(view, selector, text, deadline) do
    cond do
      rendered?(view, selector, text) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for #{inspect(selector)} with text #{inspect(text)}")

      true ->
        Process.sleep(@poll_interval_ms)
        await_rendered_until(view, selector, text, deadline)
    end
  end
end
