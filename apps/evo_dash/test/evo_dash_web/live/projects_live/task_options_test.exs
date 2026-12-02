defmodule EvoDashWeb.ProjectsLive.TaskOptionsTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.Test.SettingsAwait

  @async_wait_budget_ms 30_000
  @form "#workbench-task-composer form#task-form"
  @options "#workbench-task-composer section#task-options[aria-labelledby=task-options-title]"
  @advanced "#{@options} #task-advanced-options"
  @persist_toggle "#{@options} #persist-agent-state-toggle"
  @editor "#project-settings-root #project-settings-editor"
  @legacy_editor "#workbench-task-settings, #workspace-settings-inline, #workspace-settings-dialog"

  setup %{conn: conn} do
    root = EvoDash.Test.ConfigDir.isolate!("evodash-task-options")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evodash_task_options")

    # Use a private workspace with one resolved primary so both modes can be
    # selected, without touching the shared registry or launching a task.
    dir = Path.join(root, "primary repository")
    File.mkdir!(dir)
    {:ok, link} = EvoGit.VCT.link(dir, name: "primary")

    {:ok, workspace} =
      EvoGit.VCT.create_workspace("Task options fixture", nil, [%{"point" => link.point}], [])

    %{conn: Plug.Test.init_test_session(conn, %{}), point: workspace.point}
  end

  test "New task keeps only per-run options and persists selection across modes", %{
    conn: conn,
    point: point
  } do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point}}")
    SettingsAwait.await_rendered(view, "#workbench-project-overview [data-overview-member]")

    refute has_element?(view, "#task-options-title, #task-form")
    assert_no_settings_editor(view)

    view |> element("#overview-new-task", "New task") |> render_click()

    assert %URI{path: "/projects", query: query} =
             view |> assert_patch(@async_wait_budget_ms) |> URI.parse()

    assert URI.decode_query(query) == %{"project" => point, "wb_task" => "1"}
    assert has_element?(view, "#{@form}[phx-submit=task_submit]")
    assert has_element?(view, "#{@options} h2#task-options-title", "Task Options")
    refute has_element?(view, "#workbench-project-overview")
    assert_no_settings_editor(view)

    # An ordinary open starts in Evolve; its advanced fields and Archive stay
    # associated with the task form rather than a settings editor.
    assert_evolve_options(view)
    assert has_element?(view, "#{@options} input[type=checkbox][name=archive][form=task-form]")
    assert has_element?(view, "#{@persist_toggle}[checked]")

    view |> element(@persist_toggle) |> render_click()

    assert has_element?(view, "#{@persist_toggle}:not([checked])")
    assert_persisted_mode(view, point, "evolve_simple")

    view |> element("#{@form} #mode-option-genesis_existing") |> render_click()

    assert_mode(view, "genesis_existing")
    assert has_element?(view, "#{@options} select[name=build_system][form=task-form]")
    refute has_element?(view, @advanced)
    assert has_element?(view, "#{@persist_toggle}:not([checked])")
    assert_persisted_mode(view, point, "genesis_existing")

    view |> element("#{@form} #mode-option-evolve_simple") |> render_click()

    assert_evolve_options(view)
    assert has_element?(view, "#{@options} input[name=archive][form=task-form]")
    assert has_element?(view, "#{@persist_toggle}:not([checked])")
    assert_persisted_mode(view, point, "evolve_simple")
  end

  test "dedicated Workspace Settings never mounts task options, even with a stale compose flag",
       %{
         conn: conn,
         point: point
       } do
    {:ok, view, _html} =
      live(conn, ~p"/projects/settings?#{%{project: point, wb_task: "1"}}")

    SettingsAwait.await_rendered(view, ~s(#{@editor} [data-workspace-point="#{point}"]))

    assert has_element?(view, "#{@editor} #workspace-details-form")
    refute has_element?(view, "#task-options-title, #workbench-task-composer, #task-form")
    refute has_element?(view, @legacy_editor)
  end

  test "retired foreign-repository events are no longer routed", %{conn: conn, point: point} do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point, wb_task: "1"}}")
    assert has_element?(view, @options)

    # Exercise the actual page entry point with its mounted socket. Sending the
    # obsolete events through render_click/3 would kill the LiveView process.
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

    html = render(view)
    refute html =~ "foreign_repo"
    refute html =~ "Add Foreign Repo"
  end

  defp assert_no_settings_editor(view) do
    refute has_element?(view, "#project-settings-root, #project-settings-editor")
    refute has_element?(view, @legacy_editor)
  end

  defp assert_evolve_options(view) do
    assert_mode(view, "evolve_simple")
    refute has_element?(view, "#{@options} select[name=build_system]")
    assert has_element?(view, "#{@advanced} > summary", "Advanced options")

    for name <- ~w(node_path starting_commit resume_from) do
      assert has_element?(view, "#{@advanced} input[name=#{name}][form=task-form]")
    end
  end

  defp assert_mode(view, mode) do
    assert has_element?(view, "#{@form} input[type=hidden][name=mode][value=#{mode}]")
    assert has_element?(view, "#{@form} #mode-option-#{mode}.capsule-item-active")
  end

  defp assert_persisted_mode(view, point, mode) do
    assert_push_event(
      view,
      "persist_state",
      %{project: ^point, scope_token: ^point, task_mode: ^mode, persist_agent_state?: false},
      @async_wait_budget_ms
    )
  end
end
