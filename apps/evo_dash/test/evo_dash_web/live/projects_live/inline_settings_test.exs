defmodule EvoDashWeb.ProjectsLive.InlineSettingsTest do
  # A project IS a workspace (`docs/workspace-model.md`): the selection is the
  # workspace POINT, its member repositories ARE the task's codebase (the retired
  # `foreign_repos` opt no longer exists), and Project Settings edits that ONE
  # workspace.
  # Select through the URL, not through a mount action: no shared VCT mutations,
  # app-env runner overrides, or task launches.
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  @async_wait_budget_ms 30_000
  @poll_interval_ms 2
  @options "#workbench-task-composer section[aria-labelledby=task-options-title]"
  @settings "details#workbench-task-settings"

  setup %{conn: conn} do
    root = EvoDash.Test.ConfigDir.isolate!("evodash-inline-settings")
    EvoGit.Config.VersionState.complete_onboarding()

    {point, name} = seed_workspace!(root, "Inline settings fixture")

    %{
      conn: Plug.Test.init_test_session(conn, %{}),
      root: root,
      point: point,
      workspace_name: name
    }
  end

  test "New task opens inline options with mode-specific controls bound to the task form", %{
    conn: conn,
    point: point
  } do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point}}")

    refute has_element?(view, "#task-options-title")
    refute has_element?(view, @settings)

    view |> element("#overview-new-task", "New task") |> render_click()

    assert %{path: "/projects", query: query} =
             view |> assert_patch(@async_wait_budget_ms) |> URI.parse()

    assert URI.decode_query(query) == %{"project" => point, "wb_task" => "1"}

    assert has_element?(view, "#workbench-task-composer form#task-form[phx-submit=task_submit]")
    assert has_element?(view, "#{@options} h2#task-options-title", "Task Options")

    # A workspace runs over its ordered member repositories: the task starts in
    # the evolve mode (a genesis mode is settled onto `evolve_simple`), so the
    # genesis-only Build System control is not part of this form.
    assert has_element?(view, "#task-form input[type=hidden][name=mode][value=evolve_simple]")
    assert has_element?(view, "#task-form #mode-option-evolve_simple.capsule-item-active")
    refute has_element?(view, "#{@options} select[name=build_system]")
    assert has_element?(view, "#{@options} input[type=checkbox][name=archive][form=task-form]")

    assert has_element?(
             view,
             "#{@settings}:not([open]) > summary#workbench-task-settings-title",
             "Project Settings"
           )

    refute has_element?(view, "dialog#workbench-task-settings")
    refute has_element?(view, "#{@settings} [form=task-form]")

    # Every advanced option is associated with the task form and lives INSIDE its
    # own disclosure, never loose beside the form.
    assert has_element?(view, "#{@options} #task-advanced-options > summary", "Advanced options")

    for name <- ~w(node_path starting_commit resume_from) do
      assert has_element?(
               view,
               "#{@options} #task-advanced-options input[name=#{name}][form=task-form]"
             )
    end

    toggle = "#{@options} #persist-agent-state-toggle"
    assert has_element?(view, "#{toggle}[checked]")

    view |> element(toggle) |> render_click()

    assert has_element?(view, "#{toggle}:not([checked])")

    assert_push_event(
      view,
      "persist_state",
      %{project: ^point, scope_token: ^point, persist_agent_state?: false},
      @async_wait_budget_ms
    )

    # Switching to the already-active evolve mode keeps the same form contract.
    view |> element("#task-form #mode-option-evolve_simple") |> render_click()

    assert has_element?(view, "#task-form input[type=hidden][name=mode][value=evolve_simple]")
    refute has_element?(view, "#{@options} select[name=build_system]")
    assert has_element?(view, "#{@options} input[name=archive][form=task-form]")
    assert has_element?(view, "#{toggle}:not([checked])")
    assert has_element?(view, "#{@settings} > summary", "Project Settings")
  end

  test "inline Project Settings renders the workspace identity and its repositories", %{
    conn: conn,
    root: root,
    point: point,
    workspace_name: workspace_name
  } do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point, wb_task: "1"}}")

    # The disclosure renders synchronously and its body IS the one inline mount
    # of the settings COMPONENT: the component's own wrapper id and its own
    # editor markup, not editor state the page handed over.
    assert has_element?(view, "#{@settings} > summary", "Project Settings")
    assert has_element?(view, "#{@settings} #workspace-settings-inline")

    assert has_element?(
             view,
             "#{@settings} #workspace-settings-inline #project-workspace-details"
           )

    # The component loads its OWN editor state off-process after `prepare`, so
    # every workspace-derived fact below is awaited as the component's rendered
    # evidence before it is asserted.
    await_workspace_details(view)

    # The workspace identity is the activated selection's OWN point (`vct:///…`,
    # from the registry) — never a member repository path. The read-only
    # `#project-link-identity` row that `project_settings_tab/1` used to render
    # here went away with that pass-through; the component's point row is the
    # identity now, and it exists only after its async load.
    assert has_element?(view, "#project-workspace-details [data-workspace-point]", point)

    assert has_element?(view, "#project-workspace-details [data-workspace-point='#{point}']")

    refute has_element?(
             view,
             "#project-workspace-details [data-workspace-point='#{member_path(root)}']"
           )

    assert has_element?(view, "#workspace-name-input[value='#{workspace_name}']")
    assert has_element?(view, "#workspace-description-input")

    # The members ARE the project's codebase: one editable, ordered list with the
    # primary flagged — and no per-member writability/starting-commit fields.
    assert has_element?(view, "#project-workspace-members [data-workspace-member-id]")
    assert has_element?(view, "#project-workspace-members .badge", "Primary")
    assert has_element?(view, "#workspace-member-add input#workspace-member-input")
    refute has_element?(view, "#workspace-member-add input[name=base_sha]")
    refute has_element?(view, "#workspace-member-add input[name=writable]")

    # The retired foreign-repository editor is gone: a task never carries
    # `:foreign_repos`, the members are its extra roots.
    refute has_element?(view, "#{@settings} form[phx-submit=add_foreign_repo]")
    refute has_element?(view, "#{@settings} form[phx-submit=save_foreign_repo]")
    refute has_element?(view, "#{@settings} button", "Add Foreign Repo")
    refute has_element?(view, "#{@settings} p", "No foreign repositories registered")

    # The legacy genesis.toml block is still scoped to the PRIMARY member.
    assert has_element?(view, "#{@settings} p", "No genesis.toml — using global defaults")
    assert has_element?(view, "#{@settings} p", "Project Root")
  end

  test "the retired foreign-repository EVENTS are gone, not merely unrendered", %{
    conn: conn,
    point: point
  } do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point, wb_task: "1"}}")
    await_workspace_details(view)

    # The page keeps ONE delegating `handle_event/3` clause that routes through
    # `EvoDashWeb.ProjectsLive.Events`, whose two event lists are the ONLY
    # routing table and which defines NO catch-all. So a forged/stale click on
    # a retired event name cannot fall through to a no-op either: it dies at
    # the router. This drives the page's REAL entry point against ITS OWN live
    # socket (no fabricated assigns).
    socket = :sys.get_state(view.pid, @async_wait_budget_ms).socket

    for event <-
          ~w(add_foreign_repo save_foreign_repo remove_foreign_repo toggle_foreign_repo_writable) do
      error =
        assert_raise FunctionClauseError, fn ->
          EvoDashWeb.ProjectsLive.handle_event(event, %{}, socket)
        end

      assert %FunctionClauseError{
               module: EvoDashWeb.ProjectsLive.Events,
               function: :handle,
               arity: 3
             } = error
    end

    # Nothing was created, the page is untouched, and the retired editor is
    # still absent from the settings body.
    # OBSERVED PRODUCTION BEHAVIOUR: a genuine client click carrying one of
    # these names is not handled gracefully — the LiveView process raises and
    # dies (there is no fallback `handle_event/3` clause anywhere), so the
    # browser reconnects instead of the page silently ignoring it. Pinning that
    # with a real `render_click/3` would tear down this test's own view, which
    # is why the probe above stops at the same (real) boundary one call site
    # short of the client.
    html = render(view)
    refute html =~ "add_foreign_repo"
    refute html =~ "Add Foreign Repo"
    assert has_element?(view, "#project-workspace-members [data-workspace-member-id]")
  end

  # The fixture's member repository directory: the settings body renders it in
  # the MEMBER roster, never as the workspace identity row.
  defp member_path(root), do: Path.join(root, "primary repository")

  # One workspace (the project unit) over a single real repository, seeded into a
  # PRIVATE VCT instance so this async test never observes — or damages —
  # another test's project registry. Returns `{point, display_name}`.
  defp seed_workspace!(root, name) do
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evodash_inline_settings")

    dir = Path.join(root, "primary repository")
    File.mkdir!(dir)

    {:ok, link} = EvoGit.VCT.link(dir, name: name)

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => dir, "point" => link.point}], [])

    {workspace.point, name}
  end

  # The settings body renders the DISABLED "Loading project…" state until the
  # mount's async batch applies the workspace roster, so poll for the point row
  # that only a loaded entry can produce.
  defp await_workspace_details(view) do
    await_workspace_details(view, System.monotonic_time(:millisecond) + @async_wait_budget_ms)
  end

  defp await_workspace_details(view, deadline) do
    cond do
      has_element?(view, "#project-workspace-details [data-workspace-point]") ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("""
        The inline Project Settings body never rendered a loaded workspace within #{@async_wait_budget_ms} ms.
        #{render(view)}\
        """)

      true ->
        # The suites' poll cadence: a bounded receive, never a fixed wait.
        receive do
        after
          @poll_interval_ms -> :ok
        end

        await_workspace_details(view, deadline)
    end
  end
end
