defmodule EvoDashWeb.ProjectsLive.GitHubTest do
  @moduledoc """
  Pure, async unit tests for the helpers that survived in
  `EvoDashWeb.ProjectsLive.GitHub`.

  The socket state machine (upstream detection, the issue list with its filter,
  the issues modal and the "Fix this issue" flow) now lives in the ONE global
  owner LiveComponent `EvoDashWeb.WorkbenchGitHub`, mounted from the workbench
  top bar on every page; it is covered from a real page in
  `EvoDashWeb.ProjectsLive.GitHubPageTest` below. What is left here is the
  total, socket-free surface: the idle issue-list shape, the usable-node
  predicate and the issue display title.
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
  Page-level coverage of the GitHub owner's per-selection semantics, driven
  through the real workbench shell instead of the retired `maybe_reset/2`
  unit tests:

    1. a SELECTION CHANGE clears the resolved owner/repo (and switching back
       re-resolves it through the `:github_runner` seam);
    2. a SAME-SELECTION re-activation KEEPS the resolved state (and does not
       ask the runner again);
    3. a STALE / IN-FLIGHT result from the previous selection is dropped;
    4. the issues modal opens, closes and re-filters from a NON-`/projects`
       page (`/agents?task=…`), where the top bar mounts the same owner.

  `async: false`: the `/agents` case installs the app-env
  `:agents_commit_graph_runner` seam (the fetch child resolves it inside a
  spawned task, so `EvoDash.Test.Seam`'s process dictionary cannot reach it),
  exactly like the sibling agents page suites. The VCT link table itself is
  per-test (`EvoDash.Test.IsolatedVCT`), so nothing else here is run-wide.
  """

  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.Test.{ConfigDir, IsolatedVCT, Seam}
  alias EvoGit.TaskInfo

  @moduletag :tmp_dir

  # Load-tolerant budgets: the page's async work runs off-process on a shared
  # host. Every wait is bounded and fails loudly.
  @async_wait_budget_ms 30_000
  @poll_interval_ms 5
  @runner_reply_timeout_ms 30_000

  setup %{conn: conn} do
    # A private config dir and a private VCT instance per test: the registry is
    # a run-wide store-backed singleton, so a real `/projects` or `/agents`
    # mount must not observe (or damage) another test's row.
    ConfigDir.isolate!("evogit_dashboard_github_test_config")
    IsolatedVCT.isolate!()
    EvoGit.Config.VersionState.complete_onboarding()
    {:ok, conn: Plug.Test.init_test_session(conn, %{})}
  end

  describe "selection changes on /projects" do
    test "a selection change clears the resolved owner/repo and switching back re-resolves it",
         %{conn: conn, tmp_dir: root} do
      first = make_evolve_repo!(Path.join(root, "first"))
      second = make_evolve_repo!(Path.join(root, "second"))
      point_first = seed_workspace!(first)
      point_second = seed_workspace!(second)

      # Every detection blocks on a handshake, so the transient states are
      # observable without a sleep: the clear on switch and the re-resolution
      # on switch-back both depend on WHEN the runner answers.
      put_github_seams(github_runner: answering_upstream_runner())

      {:ok, view, _html} = live(conn, projects_path(point_first))

      first_pid = await_upstream_started(view, first)
      answer_upstream(first_pid, "acme", "widgets")
      await_github_repo(view, "acme/widgets")

      # Switch: the previous selection's status is NOT a fact about this one,
      # so the button and its owner/repo disappear immediately.
      render_click(view, "open_workspace", %{"point" => point_second})
      second_pid = await_upstream_started(view, second)

      refute has_element?(view, "#workbench-github-button")
      refute render(view) =~ "acme/widgets"

      answer_upstream(second_pid, "beta", "gadgets")
      await_github_repo(view, "beta/gadgets")

      # Switch back: the first workspace is re-resolved by the seam, never
      # resurrected from the discarded status.
      render_click(view, "open_workspace", %{"point" => point_first})
      back_pid = await_upstream_started(view, first)

      refute has_element?(view, "#workbench-github-button")
      answer_upstream(back_pid, "acme", "widgets")
      await_github_repo(view, "acme/widgets")
    end

    test "re-activating the SAME selection keeps the resolved owner/repo and asks the runner once",
         %{conn: conn, tmp_dir: root} do
      repo = make_evolve_repo!(Path.join(root, "same"))
      point = seed_workspace!(repo)
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_upstream_called, path})
          {:ok, github_upstream_result()}
        end
      )

      {:ok, view, _html} = live(conn, projects_path(point))
      await_github_repo(view, "acme/widgets")

      assert_receive {:github_upstream_called, ^repo}, @async_wait_budget_ms

      # A same-selection re-activation (the same vct point) must not clear the
      # resolved state nor spawn a second detection.
      render_click(view, "open_workspace", %{"point" => point})

      assert has_element?(
               view,
               "#workbench-github-button span.workbench-github-repo",
               "acme/widgets"
             )

      refute_receive {:github_upstream_called, _path}, 200
    end

    test "an in-flight result from the previous selection is dropped", %{
      conn: conn,
      tmp_dir: root
    } do
      stale = make_evolve_repo!(Path.join(root, "stale"))
      current = make_evolve_repo!(Path.join(root, "current"))
      point_stale = seed_workspace!(stale)
      point_current = seed_workspace!(current)

      put_github_seams(github_runner: answering_upstream_runner())

      {:ok, view, _html} = live(conn, projects_path(point_stale))

      # Selection A is in flight: its runner is parked on the handshake.
      stale_pid = await_upstream_started(view, stale)

      # The user switches to B while A is still pending; B's own answer lands.
      render_click(view, "open_workspace", %{"point" => point_current})
      current_pid = await_upstream_started(view, current)
      answer_upstream(current_pid, "beta", "gadgets")
      await_github_repo(view, "beta/gadgets")

      # Now A answers. The task always delivers its result to the view before
      # it exits, so the :DOWN proves the stale message is already queued: the
      # next render processes it.
      stale_ref = Process.monitor(stale_pid)
      answer_upstream(stale_pid, "acme", "widgets")
      assert_receive {:DOWN, ^stale_ref, :process, ^stale_pid, _reason}, @async_wait_budget_ms

      html = render(view)
      refute html =~ "acme/widgets"

      refute has_element?(
               view,
               "#workbench-github-button span.workbench-github-repo",
               "acme/widgets"
             )

      assert has_element?(
               view,
               "#workbench-github-button span.workbench-github-repo",
               "beta/gadgets"
             )
    end
  end

  describe "the GitHub owner outside /projects" do
    test "the issues modal opens from /agents and lists the fetched issues",
         %{conn: conn, tmp_dir: root} do
      task = seed_scoped_task!(Path.join(root, "agents-repo"))
      put_github_seams(github_runner: ok_upstream_runner(), github_issues_runner: issues_runner())

      {:ok, view, _html} = live(conn, agents_path(task))
      await_github_repo(view, "acme/widgets")

      html = view |> element("#workbench-github-button") |> render_click()

      assert html =~ "github-issues-modal"
      await_modal_text(view, "#42")
      assert has_element?(view, "#github-issues-modal", "Fix the thing")
    end

    test "closing the modal with its close control removes it", %{conn: conn, tmp_dir: root} do
      task = seed_scoped_task!(Path.join(root, "agents-repo"))
      put_github_seams(github_runner: ok_upstream_runner(), github_issues_runner: issues_runner())

      {:ok, view, _html} = live(conn, agents_path(task))
      await_github_repo(view, "acme/widgets")
      view |> element("#workbench-github-button") |> render_click()
      await_modal_text(view, "#42")

      html = view |> element(~s(#github-issues-modal button[title="Close"])) |> render_click()

      refute html =~ "github-issues-modal"
      refute has_element?(view, "#github-issues-modal")
    end

    test "Escape closes the modal", %{conn: conn, tmp_dir: root} do
      task = seed_scoped_task!(Path.join(root, "agents-repo"))
      put_github_seams(github_runner: ok_upstream_runner(), github_issues_runner: issues_runner())

      {:ok, view, _html} = live(conn, agents_path(task))
      await_github_repo(view, "acme/widgets")
      view |> element("#workbench-github-button") |> render_click()
      await_modal_text(view, "#42")

      html = view |> element("#github-issues-modal") |> render_keydown(%{"key" => "Escape"})

      refute html =~ "github-issues-modal"
      refute has_element?(view, "#github-issues-modal")
    end

    test "the modal's own filter re-fetches the issues with the NEW state",
         %{conn: conn, tmp_dir: root} do
      task = seed_scoped_task!(Path.join(root, "agents-repo"))
      test_pid = self()

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, opts ->
          state = Keyword.get(opts, :state)
          send(test_pid, {:issues_fetched, state})
          {:ok, [issue_fixture(1, "Issue for #{state}")]}
        end
      )

      {:ok, view, _html} = live(conn, agents_path(task))
      await_github_repo(view, "acme/widgets")
      view |> element("#workbench-github-button") |> render_click()

      assert_receive {:issues_fetched, "open"}, @async_wait_budget_ms
      await_modal_text(view, "Issue for open")

      html =
        view
        |> element(~s(#github-issues-modal button[phx-value-state="closed"]))
        |> render_click()

      assert_receive {:issues_fetched, "closed"}, @async_wait_budget_ms
      assert html =~ "github-issues-modal"
      await_modal_text(view, "Issue for closed")
      refute render(view) =~ "Issue for open"
    end
  end

  # --- page helpers ---------------------------------------------------------

  defp projects_path(point), do: "/projects?" <> URI.encode_query(%{"project" => point})

  defp agents_path(task), do: ~p"/agents?#{[task: task]}"

  # The tmp "repository" a workspace points at: a real git repo with a file
  # that settles the page's task mode. The upstream detection itself goes
  # through the `:github_runner` seam, so no gh or git call is ever made.
  defp make_evolve_repo!(dir) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "CONTEXT.md"), "# Test project\n")
    git_init!(dir)
    dir
  end

  # Seeds ONE workspace over `path` in THIS test's private VCT instance (the
  # repository is linked and becomes the workspace's primary member, exactly
  # as the product does) and returns its point.
  defp seed_workspace!(path) do
    name = Path.basename(path) <> "-" <> Integer.to_string(System.unique_integer([:positive]))
    assert {:ok, link} = EvoGit.VCT.link(path, name: name)
    members = [%{"path" => path, "point" => link.point}]

    assert {:ok, %EvoGit.VCT.Link{}} =
             EvoDash.NodeContext.create_workspace(node(), name, nil, members, [])

    assert {:ok, entry} = EvoDash.NodeContext.workspace_for_path(node(), path)
    entry.point
  end

  # A REAL task row whose `project_path` is the tmp repo, i.e. exactly what
  # `EvoDashWeb.Layouts.app` forwards as the top bar's `project` on a scoped
  # `/agents` page.
  defp seed_scoped_task!(repo) do
    File.mkdir_p!(repo)
    git_init!(repo)
    task = "github-owner-task-#{System.unique_integer([:positive])}"

    assert :ok =
             EvoGit.Store.put_task(%TaskInfo{
               id: task,
               type: :evolve,
               status: :running,
               started_at: DateTime.utc_now(),
               opts: [path: repo, objective: "Inspect #{task}"]
             })

    on_exit(fn -> EvoGit.Store.delete_task(task) end)
    stub_commit_graph()
    task
  end

  defp git_init!(dir) do
    {_output, 0} = System.cmd("git", ["init", "--quiet", dir], stderr_to_stdout: true)
    :ok
  end

  # The legacy (app-env) commit-graph seam: the fetch child resolves it inside
  # a spawned task, so the process-dictionary `EvoDash.Test.Seam` cannot reach
  # it. This module already runs serially.
  defp stub_commit_graph do
    previous = Application.fetch_env(:evo_dash, :agents_commit_graph_runner)

    on_exit(fn ->
      case previous do
        {:ok, runner} -> Application.put_env(:evo_dash, :agents_commit_graph_runner, runner)
        :error -> Application.delete_env(:evo_dash, :agents_commit_graph_runner)
      end
    end)

    Application.put_env(:evo_dash, :agents_commit_graph_runner, fn _, _, _, _, _ ->
      {:ok, %{commits: [], refs: %{}}}
    end)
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

  # Polls the RENDERED page: `has_element?/2` round-trips through the view, so
  # a pending async result is processed before the next probe.
  defp await_rendered(view, selector, text, budget) do
    deadline = System.monotonic_time(:millisecond) + budget

    poll = fn poll ->
      cond do
        has_element?(view, selector, text) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("timed out waiting for #{inspect(selector)} to contain #{inspect(text)}")

        true ->
          receive do
          after
            @poll_interval_ms -> :ok
          end

          poll.(poll)
      end
    end

    poll.(poll)
  end

  defp await_github_repo(view, label) do
    await_rendered(
      view,
      "#workbench-github-button span.workbench-github-repo",
      label,
      @async_wait_budget_ms
    )
  end

  defp await_modal_text(view, text) do
    await_rendered(view, "#github-issues-modal", text, @async_wait_budget_ms)
  end
end
