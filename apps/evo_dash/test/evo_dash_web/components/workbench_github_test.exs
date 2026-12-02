# Mount the Git pane and its Issues owner without the rest of the workbench.
# Define the host first so ExUnit can start the tests as soon as they compile.
defmodule EvoDashWeb.WorkbenchGitHubTest.Host do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     socket
     |> assign(:owner, Map.fetch!(session, "owner"))
     |> assign(:owner_phases, Map.get(session, "owner_phases", %{}))}
  end

  # The PARENT owns the owner's attrs: a `send_update/2` would be clobbered by
  # the next parent render, so the phase switch is a parent event instead.
  @impl true
  def handle_event("set_owner", %{"phase" => phase}, socket) do
    {:noreply, assign(socket, :owner, Map.fetch!(socket.assigns.owner_phases, phase))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="workbench-github-test-host">
      <button
        :for={{phase, _owner} <- @owner_phases}
        id={"github-owner-phase-" <> phase}
        type="button"
        phx-click="set_owner"
        phx-value-phase={phase}
      >
        {phase}
      </button>
      <aside :if={@owner.git_project} id="workbench-git"></aside>
      <.live_component module={EvoDashWeb.WorkbenchGitHub} id="workbench-github-owner" {@owner} />
    </div>
    """
  end
end

defmodule EvoDashWeb.WorkbenchGitHubTest do
  @moduledoc """
  Component contracts for the Git pane's Issues footer and its modal owner.

  The private host exercises the `WorkbenchGitHub` owner's portaled `ProjectGit`
  pane, the footer's push to the owner, and modal filters and errors.
  Unit sockets pin the request guards that drop stale results; the host also
  covers detection and modal lifecycle across selection and path changes.

  The GitHub runners use per-test seams.
  """

  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.Test.Seam
  alias EvoDashWeb.GitHubComponents
  alias EvoDashWeb.ProjectsLive.FixIssue
  alias EvoDashWeb.ProjectsLive.GitHub
  alias EvoDashWeb.WorkbenchGitHub

  # Every wait is bounded and generous: the async runners execute off-process
  # on a shared host and real breakage must fail loudly, never flake.
  @await_ms 30_000
  @poll_ms 2

  # The detected repository OS path (never a `vct:` point).
  @repo "/repos/workbench-github"
  @git_portal "template#workbench-git-portal[data-phx-portal='#workbench-git']"
  @git_slug "#{@git_portal} .workbench-git-github-slug"
  @issues_button "#{@git_portal} #workbench-git-github-issues"
  @issues_modal "#workbench-github-owner #github-issues-modal"

  # `LaunchOptions.apply/2` -> `ModelSelectionScope.bundle/1` -> `FixIssue.start/3`
  # renders a refusal for a parent bundle that carries no model selection. The
  # expected line is produced by the real start path (never hand-typed) below.
  defp no_model_selection_refusal do
    assigns =
      Map.merge(parent_launch_bundle(), %{
        active_project_path: @repo,
        current_node_id: nil,
        current_node: node()
      })

    assert {:error, message} = FixIssue.start(assigns, "GitHub issue #7", "# issue body")
    message
  end

  # The same parent-supplied picker bundle `/projects` forwards when it is not
  # ready: `parent_launch_bundle?/1` sees the `:model_selection` key and the
  # owner therefore never loads one on demand during these tests.
  defp parent_launch_bundle do
    %{
      model_selection: nil,
      model_selection_scope: {nil, node()},
      model_selection_ready?: true,
      pending_model_selection: nil
    }
  end

  defp owner_attrs(overrides) do
    attrs =
      Map.merge(
        %{
          project: @repo,
          active_project_path: @repo,
          detection_path: @repo,
          current_node_id: nil,
          current_node: node(),
          gate_active?: false,
          launch_assigns: parent_launch_bundle()
        },
        overrides
      )

    Map.put_new(attrs, :git_project, attrs.active_project_path)
  end

  # Every phase carries a COMPLETE attr set (merged over the defaults), so the
  # component identity stays constant across a phase switch — load-bearing for
  # the bounce test: an identity change would take the `reset_state` branch and
  # mask the detection-latch bug.
  defp mount_owner(conn, attrs, phases \\ %{}) do
    live_isolated(conn, EvoDashWeb.WorkbenchGitHubTest.Host,
      session: %{
        "owner" => owner_attrs(attrs),
        "owner_phases" =>
          Map.new(phases, fn {phase, phase_attrs} ->
            {to_string(phase), owner_attrs(phase_attrs)}
          end)
      }
    )
  end

  # The three runner seams the owner resolves at dispatch time. Each test
  # overrides only what it exercises; the defaults would otherwise reach the
  # real gh/git adapters.
  defp put_github_seams(overrides \\ []) do
    defaults = [
      {:github_runner,
       fn _node, _path ->
         {:ok,
          %{
            owner: "acme",
            repo: "widgets",
            gh_available: true,
            url: "https://github.com/acme/widgets"
          }}
       end},
      {:github_issues_runner,
       fn _node, _path, opts ->
         {:ok, [issue_fixture(7, "Broken issue", Keyword.get(opts, :state))]}
       end},
      {:github_issue_markdown_runner, fn _node, _path, _number -> {:ok, "# issue body"} end}
    ]

    Seam.put_all(Keyword.merge(defaults, overrides))
    :ok
  end

  defp issue_fixture(number, title, state) do
    %{
      number: number,
      title: title,
      state: state || "open",
      labels: ["bug"],
      url: "https://github.com/acme/widgets/issues/#{number}",
      author: "octocat",
      created_at: "2026-08-01T10:00:00Z"
    }
  end

  defp upstream_result do
    %{owner: "acme", repo: "widgets", gh_available: true, url: "https://github.com/acme/widgets"}
  end

  # --- item 5: the owner renders no GitHub UI --------------------------------

  describe "an owner with nothing to show" do
    test "renders an empty div.contents when no selection exists at all", %{conn: conn} do
      put_github_seams()

      {:ok, view, _html} =
        mount_owner(conn, %{
          project: nil,
          active_project_path: nil,
          detection_path: nil,
          current_node_id: nil,
          current_node: nil
        })

      assert_owner_empty(view)
      refute has_element?(view, @git_portal)
    end

    test "renders nothing for a selection with no detection path (an unresolvable workspace)",
         %{conn: conn} do
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_runner_called, path})
          {:ok, upstream_result()}
        end
      )

      {:ok, view, _html} =
        mount_owner(conn, %{
          project: "vct:///workspaces/empty",
          active_project_path: "vct:///workspaces/empty",
          detection_path: nil
        })

      assert_owner_empty(view)
      # No repository behind the selection -> the check is never even dispatched.
      refute_receive {:github_runner_called, _path}, 100
    end

    test "renders nothing when the upstream check fails", %{conn: conn} do
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_runner_called, path, self()})
          {:error, :no_github_upstream}
        end
      )

      {:ok, view, _html} =
        mount_owner(conn, %{project: @repo, active_project_path: @repo, detection_path: @repo})

      # The runner proves the check DISPATCHED for the detected path; the
      # task-exit DOWN proves its answer is already queued, so the next render
      # applies the failed result before the absence assertions look at the DOM.
      assert_receive {:github_runner_called, @repo, task_pid}, @await_ms
      await_task_down(task_pid)
      render(view)

      assert_owner_empty(view)
    end

    test "renders nothing for a gated or remote-inactive target", %{conn: conn} do
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_runner_called, path})
          {:ok, upstream_result()}
        end
      )

      # A selected remote whose resolved node is still the LOCAL node (the
      # connection is pending/inactive) and the connection gate is closed: the
      # target is NOT usable, so detection is skipped entirely.
      {:ok, view, _html} =
        mount_owner(conn, %{
          project: @repo,
          active_project_path: @repo,
          detection_path: @repo,
          current_node_id: "server-1",
          current_node: node(),
          gate_active?: false
        })

      assert_owner_empty(view)
      refute_receive {:github_runner_called, _path}, 100
    end
  end

  # --- the detection latch across a path bounce -----------------------------

  describe "the detection latch across a path bounce" do
    test "a detection_path bounce P -> nil -> P re-runs the upstream check", %{conn: conn} do
      test_pid = self()

      # The check is GATED: it reports its dispatch, then waits for this test to
      # release it. That is the production window — the bounce happens while the
      # check is still in flight (`github_status: :checking` and the `detect_key`
      # latch it set are both live), and the bounce's `put_github_status(nil)`
      # must clear the latch so the pre-bounce result is dropped instead of
      # being applied (or masking the wedge).
      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_runner_called, path, self()})

          receive do
            :release_github_runner -> :ok
          after
            @await_ms -> :ok
          end

          {:ok, upstream_result()}
        end
      )

      # `detect` and `no_path` carry COMPLETE attr sets that differ ONLY in
      # `detection_path`, so the phase switch keeps the identity constant (an
      # identity change would take the `reset_state` branch and mask the latch).
      {:ok, view, _html} =
        mount_owner(conn, %{}, %{
          detect: %{detection_path: @repo},
          no_path: %{detection_path: nil}
        })

      # Check #1 is still in flight, so the pane does not offer Issues yet.
      assert_receive {:github_runner_called, @repo, first}, @await_ms
      assert_owner_empty(view)

      # P -> nil: the owner stays mounted, but the status is withdrawn.
      view |> element("#github-owner-phase-no_path") |> render_click()
      assert_owner_empty(view)

      # Release the pre-bounce check: its result must NOT be applied (the
      # status is no longer `:checking`), so it cannot hide the wedge.
      send(first, :release_github_runner)
      await_task_down(first)

      # nil -> P: the same identity and the same path must be checked AGAIN.
      view |> element("#github-owner-phase-detect") |> render_click()

      # Pre-fix this second check never ran: `put_github_status(nil)` took its
      # unchanged-status fast path without clearing `detect_key`, so the latch
      # `{identity, @repo}` survived the nil publish and `maybe_check/2` refused
      # to dispatch — this `assert_receive` timed out and the pane never offered
      # Issues again.
      assert_receive {:github_runner_called, @repo, second}, @await_ms
      send(second, :release_github_runner)
      await_task_down(second)

      await_git_element(view, @git_slug, "acme/widgets")
      assert has_git_element?(view, @issues_button, "Issues")
    end
  end

  # --- item 6: stale results are dropped ------------------------------------

  describe "stale async results" do
    test "a status result for another request scope or node is dropped" do
      current = {make_ref(), nil, @repo}
      stale = {make_ref(), nil, @repo}

      socket =
        unit_socket(
          github_status: %{state: :checking, owner: nil, repo: nil},
          github_status_request: current,
          detection_path: @repo
        )

      result = %{gh_available: true, owner: "acme", repo: "widgets"}

      # Another request ref: the socket is returned untouched.
      assert {:noreply, unchanged} =
               WorkbenchGitHub.handle_async(
                 {:github_status_result, @repo, node(), stale},
                 {:ok, {:github_request, stale, {:ok, result}}},
                 socket
               )

      assert unchanged.assigns == socket.assigns

      # The scope matches but the key's node element does not: still dropped.
      assert {:noreply, wrong_node} =
               WorkbenchGitHub.handle_async(
                 {:github_status_result, @repo, :other@remote, current},
                 {:ok, {:github_request, current, {:ok, result}}},
                 socket
               )

      assert wrong_node.assigns == socket.assigns

      # POSITIVE CONTROL: the CURRENT scope is applied.
      assert {:noreply, applied} =
               WorkbenchGitHub.handle_async(
                 {:github_status_result, @repo, node(), current},
                 {:ok, {:github_request, current, {:ok, result}}},
                 socket
               )

      assert applied.assigns.github_status == %{state: :ok, owner: "acme", repo: "widgets"}
      assert applied.assigns.github_status_request == nil
    end

    test "a status result spawned before a detection_path bounce is still dropped after it" do
      # The POST-bounce socket: the nil publish cleared the status, the request
      # key and the latch, so nothing about the pre-bounce scope is current.
      bounced =
        unit_socket(
          github_status: nil,
          github_status_request: nil,
          detect_key: nil,
          detection_path: @repo
        )

      # The scope a check spawned BEFORE the bounce carried. Its PATH is the
      # same re-detected repository, so only the ref (and the cleared request
      # key) tell it apart from a current check: the clear must not make the
      # stale scope look current again.
      stale = {make_ref(), nil, @repo}
      result = {:ok, %{gh_available: true, owner: "acme", repo: "widgets"}}

      assert {:noreply, unchanged} =
               WorkbenchGitHub.handle_async(
                 {:github_status_result, @repo, node(), stale},
                 {:ok, {:github_request, stale, result}},
                 bounced
               )

      assert unchanged.assigns == bounced.assigns

      # POSITIVE CONTROL: the same result under a CURRENT scope IS applied.
      current = {make_ref(), nil, @repo}

      checking =
        unit_socket(
          github_status: %{state: :checking, owner: nil, repo: nil},
          github_status_request: current,
          detection_path: @repo
        )

      assert {:noreply, applied} =
               WorkbenchGitHub.handle_async(
                 {:github_status_result, @repo, node(), current},
                 {:ok, {:github_request, current, result}},
                 checking
               )

      assert applied.assigns.github_status == %{state: :ok, owner: "acme", repo: "widgets"}
    end

    test "an issues result for another scope, node or filter is dropped" do
      current = {make_ref(), nil, @repo}
      stale = {make_ref(), nil, @repo}

      socket =
        unit_socket(
          github_modal_open: true,
          github_issues: %{
            status: :loading,
            error: nil,
            state_filter: "open",
            issues: []
          },
          github_issues_request: current,
          detection_path: @repo
        )

      issues = [issue_fixture(1, "Issue for open", "open")]

      assert {:noreply, unchanged} =
               WorkbenchGitHub.handle_async(
                 {:github_issues_result, @repo, node(), "open", stale},
                 {:ok, {:github_request, stale, {:ok, issues}}},
                 socket
               )

      assert unchanged.assigns == socket.assigns

      # The scope is current but the result belongs to a DIFFERENT state filter.
      assert {:noreply, wrong_filter} =
               WorkbenchGitHub.handle_async(
                 {:github_issues_result, @repo, node(), "closed", current},
                 {:ok, {:github_request, current, {:ok, issues}}},
                 socket
               )

      assert wrong_filter.assigns == socket.assigns

      # The scope and filter are current but the key's node element is not.
      assert {:noreply, wrong_node} =
               WorkbenchGitHub.handle_async(
                 {:github_issues_result, @repo, :other@remote, "open", current},
                 {:ok, {:github_request, current, {:ok, issues}}},
                 socket
               )

      assert wrong_node.assigns == socket.assigns

      # POSITIVE CONTROL.
      assert {:noreply, applied} =
               WorkbenchGitHub.handle_async(
                 {:github_issues_result, @repo, node(), "open", current},
                 {:ok, {:github_request, current, {:ok, issues}}},
                 socket
               )

      assert applied.assigns.github_issues.status == :ok
      assert applied.assigns.github_issues.issues == issues
      assert applied.assigns.github_issues_request == nil
    end

    test "a markdown result for another scope or node does not start a fix" do
      current = {make_ref(), nil, @repo}
      stale = {make_ref(), nil, @repo}

      socket =
        unit_socket(
          github_modal_open: true,
          github_fixing: 7,
          github_fix_request: current,
          github_issues: %{
            status: :ok,
            error: nil,
            state_filter: "open",
            issues: [issue_fixture(7, "Broken issue", "open")]
          },
          detection_path: @repo
        )

      # A stale result fetching markdown must never reach `FixIssue.start/3`.
      assert {:noreply, unchanged} =
               WorkbenchGitHub.handle_async(
                 {:github_fix_result, @repo, node(), 7, stale},
                 {:ok, {:github_request, stale, {:ok, "# issue body"}}},
                 socket
               )

      assert unchanged.assigns == socket.assigns
      assert unchanged.assigns.github_fixing == 7

      # Correct scope, wrong issue number: also dropped.
      assert {:noreply, wrong_number} =
               WorkbenchGitHub.handle_async(
                 {:github_fix_result, @repo, node(), 8, current},
                 {:ok, {:github_request, current, {:ok, "# issue body"}}},
                 socket
               )

      assert wrong_number.assigns == socket.assigns

      assert {:noreply, wrong_node} =
               WorkbenchGitHub.handle_async(
                 {:github_fix_result, @repo, :other@remote, 7, current},
                 {:ok, {:github_request, current, {:ok, "# issue body"}}},
                 socket
               )

      assert wrong_node.assigns == socket.assigns

      # POSITIVE CONTROL: the current request's ERROR is surfaced (an error is
      # used so the assertion never starts a real task).
      assert {:noreply, applied} =
               WorkbenchGitHub.handle_async(
                 {:github_fix_result, @repo, node(), 7, current},
                 {:ok, {:github_request, current, {:error, :gh_not_available}}},
                 socket
               )

      assert applied.assigns.github_fixing == nil
      assert applied.assigns.github_fix_request == nil
      assert applied.assigns.github_fix_error == GitHubComponents.error_message(:gh_not_available)
    end
  end

  describe "the Git pane's Issues footer" do
    test "opens the owner's modal and fetches each selected filter", %{conn: conn} do
      test_pid = self()

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:status_fetch, path})
          {:ok, upstream_result()}
        end,
        github_issues_runner: fn _node, path, opts ->
          send(test_pid, {:issues_fetch, path, opts})

          case Keyword.fetch!(opts, :state) do
            "open" -> {:ok, [issue_fixture(42, "Fix the thing", "open")]}
            "closed" -> {:ok, []}
            "all" -> {:error, {:gh, 1, "gh auth login required\n"}}
          end
        end
      )

      {:ok, view, _html} = mount_owner(conn, %{})
      await_git_element(view, @git_slug, "acme/widgets")
      assert_receive {:status_fetch, @repo}, @await_ms
      refute has_element?(view, "#workbench-github-owner button")
      refute has_element?(view, @issues_modal)

      open_issues(view)
      assert has_element?(view, @issues_modal)
      assert_receive {:issues_fetch, @repo, [state: "open"]}, @await_ms
      await_rendered(view, @issues_modal, "#42")
      assert has_element?(view, @issues_modal, "Fix the thing")

      view |> element(@issues_modal <> ~s( button[phx-value-state="closed"])) |> render_click()
      assert_receive {:issues_fetch, @repo, [state: "closed"]}, @await_ms
      await_rendered(view, @issues_modal, "No closed issues")
      refute has_element?(view, @issues_modal, "Fix the thing")

      view |> element(@issues_modal <> ~s( button[phx-value-state="all"])) |> render_click()
      assert_receive {:issues_fetch, @repo, [state: "all"]}, @await_ms
      await_rendered(view, @issues_modal <> " [role=alert]", "gh auth login required")
    end

    test "changing selection closes Issues and drops the previous selection's in-flight list",
         %{conn: conn} do
      test_pid = self()
      next_repo = @repo <> "-next"

      put_github_seams(
        github_runner: fn _node, path ->
          repo = if path == @repo, do: "widgets", else: "next"
          {:ok, %{upstream_result() | repo: repo}}
        end,
        github_issues_runner: fn _node, path, _opts ->
          send(test_pid, {:issues_in_flight, path, self()})

          receive do
            {:release_issues, issue} -> {:ok, [issue]}
          after
            @await_ms -> {:error, :timeout}
          end
        end
      )

      {:ok, view, _html} =
        mount_owner(conn, %{}, %{
          next: %{project: next_repo, active_project_path: next_repo, detection_path: next_repo}
        })

      open_issues(view)
      assert_receive {:issues_in_flight, @repo, previous}, @await_ms
      assert has_element?(view, @issues_modal)

      view |> element("#github-owner-phase-next") |> render_click()
      refute has_element?(view, @issues_modal)
      await_git_element(view, @git_slug, "acme/next")

      open_issues(view)
      assert_receive {:issues_in_flight, ^next_repo, current}, @await_ms
      send(previous, {:release_issues, issue_fixture(42, "Previous repository issue", "open")})
      await_task_down(previous)
      assert has_element?(view, @issues_modal, "Loading issues…")
      refute has_element?(view, @issues_modal, "Previous repository issue")

      send(current, {:release_issues, issue_fixture(7, "Current repository issue", "open")})
      await_rendered(view, @issues_modal, "Current repository issue")
    end
  end

  # --- item 8: fix refusal surface ------------------------------------------

  describe "a refused fix" do
    test "lands verbatim in #github-fix-error, keeps the modal open, and clears on close/reopen and filter",
         %{conn: conn} do
      test_pid = self()

      put_github_seams(
        github_issues_runner: fn _node, path, opts ->
          state = Keyword.get(opts, :state)
          send(test_pid, {:issues_fetch, path, state})
          {:ok, [issue_fixture(7, "Issue for #{state}", state)]}
        end
      )

      {:ok, view, _html} = mount_owner(conn, %{})
      refusal = no_model_selection_refusal()

      open_issues(view)
      assert_receive {:issues_fetch, @repo, "open"}, @await_ms
      await_rendered(view, @issues_modal, "Issue for open")

      # The markdown runner succeeds; the launch then refuses for lack of a
      # model selection, so the REAL `FixIssue.start/3` message is surfaced.
      view |> element(~s(#github-issues-modal button[phx-value-number="7"])) |> render_click()

      await_rendered(view, "#github-fix-error", refusal)
      assert has_element?(view, ~s(#github-fix-error[role="alert"]))
      assert has_element?(view, "#github-fix-error", refusal)
      # Nothing was started, so the modal stays open for a retry.
      assert has_element?(view, "#github-issues-modal")

      # Close clears it; reopening starts from a clean slate.
      view |> element(~s(#github-issues-modal button[title="Close"])) |> render_click()
      refute has_element?(view, "#github-issues-modal")
      refute has_element?(view, "#github-fix-error")

      open_issues(view)
      assert_receive {:issues_fetch, @repo, "open"}, @await_ms
      await_rendered(view, @issues_modal, "Issue for open")
      refute has_element?(view, "#github-fix-error")

      # Refuse again, then change the filter: a new fetch clears the error.
      view |> element(~s(#github-issues-modal button[phx-value-number="7"])) |> render_click()
      await_rendered(view, "#github-fix-error", refusal)

      view |> element(~s(#github-issues-modal button[phx-value-state="closed"])) |> render_click()
      assert_receive {:issues_fetch, @repo, "closed"}, @await_ms
      refute has_element?(view, "#github-fix-error")
      await_rendered(view, "#github-issues-modal", "Issue for closed")
      assert has_element?(view, "#github-issues-modal")
    end
  end

  # --- unit socket ----------------------------------------------------------

  # The component's own assign shape, without a LiveView: `handle_async/3`
  # only reads assigns. `transport_pid: self()` makes `connected?/1` true (so
  # the status publish path is exercised) and lets `send_update/2` reach this
  # process harmlessly.
  defp unit_socket(overrides) do
    overrides = Map.new(overrides)

    base = %{
      __changed__: %{},
      identity: {Map.get(overrides, :current_node_id), Map.get(overrides, :active_project_path)},
      project: nil,
      active_project_path: @repo,
      detection_path: @repo,
      current_node_id: nil,
      current_node: node(),
      targets: [],
      statuses: %{},
      gate_active?: false,
      launch_assigns: parent_launch_bundle(),
      launch_bundle: nil,
      launch_bundle_identity: {nil, node()},
      launch_bundle_request: nil,
      github_status: nil,
      github_status_request: nil,
      github_modal_open: false,
      github_issues: GitHub.idle_issues(),
      github_issues_request: nil,
      github_fixing: nil,
      github_fix_request: nil,
      github_fix_error: nil,
      detect_key: nil,
      flash: %{}
    }

    %Phoenix.LiveView.Socket{
      transport_pid: self(),
      assigns: Map.merge(base, overrides)
    }
  end

  # LiveViewTest does not run the footer hook. Send the same event to the
  # actual selector published by the Git pane, rather than a test-only button.
  defp open_issues(view) do
    await_git_element(view, @issues_button)

    doc = view |> render() |> Floki.parse_document!()
    assert [_pane] = Floki.find(doc, "#workbench-git-content")
    assert [target] = Floki.attribute(doc, @issues_button, "data-github-push-target")
    assert has_element?(view, target)

    view |> with_target(target) |> render_hook("open_github_issues", %{})
  end

  # --- assertions and bounded waits -----------------------------------------

  # With no GitHub upstream, the pane offers no Issues action and its owner
  # renders no modal, flash or alert.
  defp assert_owner_empty(view) do
    html = render(view)
    doc = Floki.parse_document!(html)

    assert [owner] = Floki.find(doc, "#workbench-github-owner")
    assert Floki.attribute(owner, "class") == ["contents"]
    # LiveViewTest leaves the Git pane in its portal template instead of moving it.
    assert owner |> Floki.children(include_text: false) |> Floki.filter_out(@git_portal) == []

    assert Floki.find(doc, @issues_button) == []
    refute has_element?(view, @issues_modal)
    refute has_element?(view, "#github-fix-error")
    refute has_element?(view, "#flash-error")
    refute html =~ "acme/widgets"
    refute html =~ "Could not load GitHub issues"
  end

  # LiveViewTest selectors do not descend into template contents.
  defp has_git_element?(view, selector, text) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> Enum.any?(fn node -> is_nil(text) or String.contains?(Floki.text(node), text) end)
  end

  defp await_git_element(view, selector, text \\ nil) do
    await(
      view,
      fn -> has_git_element?(view, selector, text) end,
      "portal element #{inspect(selector)} with text #{inspect(text)}"
    )
  end

  defp await_rendered(view, selector, text) do
    await(
      view,
      fn -> has_element?(view, selector, text) end,
      "#{inspect(selector)} to contain #{inspect(text)}"
    )
  end

  defp await(view, predicate, label) do
    deadline = System.monotonic_time(:millisecond) + @await_ms
    do_await(view, predicate, label, deadline)
  end

  defp do_await(view, predicate, label, deadline) do
    cond do
      predicate.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for #{label} — page: #{render(view)}")

      true ->
        # Poll cadence only (never a fixed sleep): LiveViewTest processes the
        # view's queued async results on every `has_element?` round-trip.
        receive do
        after
          @poll_ms -> :ok
        end

        do_await(view, predicate, label, deadline)
    end
  end

  # The runner's task sends its result to the view and then exits, so its DOWN
  # proves the result is already queued for the next render.
  defp await_task_down(task_pid) do
    ref = Process.monitor(task_pid)
    assert_receive {:DOWN, ^ref, :process, ^task_pid, _reason}, @await_ms
  end
end
