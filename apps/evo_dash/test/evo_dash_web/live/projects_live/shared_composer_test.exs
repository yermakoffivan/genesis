defmodule EvoDashWeb.ProjectsLive.TaskComposerTest do
  # A workspace groups one or more projects (`docs/workspace-model.md`): the page's selection is
  # the workspace POINT (`vct:///workspaces/<slug>`), which is also the task's
  # execution/admission path. Select through the URL, not through a mount action:
  # no shared VCT mutations, app-env runner overrides, or task launches.
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  @async_wait_budget_ms 30_000
  @shell ".workbench-composer[data-composer-kind=task]"
  @form "#{@shell} form#task-form"

  test "New task mounts one shared editor and its quality control updates the project draft", %{
    conn: conn
  } do
    root = EvoDash.Test.ConfigDir.isolate!("evodash-task-composer")
    EvoGit.Config.VersionState.complete_onboarding()
    point = seed_workspace!(root, "Task composer fixture")

    {:ok, view, _} = live(conn, ~p"/projects?#{%{project: point}}")
    assert has_element?(view, "#workbench-project-overview[data-overview-kind=workspace]")
    refute has_element?(view, ".workbench-composer")

    view |> element("#overview-new-task", "New task") |> render_click()

    assert %URI{path: "/projects", query: query} =
             view |> assert_patch(@async_wait_budget_ms) |> URI.parse()

    assert URI.decode_query(query) == %{"project" => point, "wb_task" => "1"}
    refute has_element?(view, "#workbench-project-overview")

    doc = view |> render() |> Floki.parse_document!()
    assert [_] = Floki.find(doc, ".workbench-composer")
    assert [_] = Floki.find(doc, "form#task-form")

    assert has_element?(view, "#workbench-task-composer #{@form}[phx-submit=task_submit]")
    assert has_element?(view, "#{@form} textarea#prompt[name=prompt][phx-hook=AdaptiveInput]")
    assert has_element?(view, "#{@form} button#task-launch-button[type=submit]")

    balanced = "#{@form} #quality-level-balanced"
    high = "#{@form} #quality-level-high_quality"
    assert has_element?(view, ~s(#{balanced}[aria-pressed="true"]))
    assert has_element?(view, ~s(#{high}[aria-pressed="false"]))

    view |> element(high, "High quality") |> render_click()

    assert has_element?(view, ~s(#{balanced}[aria-pressed="false"]))
    assert has_element?(view, ~s(#{high}[aria-pressed="true"]))

    assert_push_event(
      view,
      "persist_state",
      %{project: ^point, scope_token: ^point, quality_level: "high_quality"},
      @async_wait_budget_ms
    )
  end

  # One workspace (the top-level unit) over a single real repository, seeded into
  # a PRIVATE VCT instance so this async test never observes — or damages —
  # another test's project registry. `EvoDash.Test.IsolatedVCT.isolate!/1`
  # designates the instance for this process, and `EvoDash.VCTScope` resolves
  # that designation through `$callers`/`$ancestors` for the mounted page and
  # the load tasks it supervises. Returns the workspace point.
  defp seed_workspace!(root, name) do
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evodash_workspace")

    dir = Path.join(root, "primary repository")
    File.mkdir!(dir)

    {:ok, link} = EvoGit.VCT.link(dir, name: name)

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => dir, "point" => link.point}], [])

    workspace.point
  end
end

defmodule EvoDashWeb.ProjectsLive.AssistantComposerTest do
  # Following the live navigation mounts HomeLive and writes the shared ChatHistory.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @async_wait_budget_ms 30_000
  @poll_interval_ms 2
  @page "#workbench-page[data-workbench-page=assistant]"
  @shell ".workbench-composer[data-composer-kind=assistant]"
  @form "#{@shell} form#chat-form"
  @input "#{@form} textarea#chat-message-input[name=message][phx-hook=AssistantComposer]"

  test "Chat with Assistant opens a project-scoped shared composer and keeps an unsent draft", %{
    conn: conn
  } do
    root = EvoDash.Test.ConfigDir.isolate!("evodash-assistant-composer")
    EvoGit.Config.VersionState.complete_onboarding()
    {point, name} = seed_workspace!(root, "Composer fixture")

    {:ok, projects, _} = live(conn, ~p"/projects?#{%{project: point}}")

    assert has_element?(projects, "#workbench-project-overview[data-overview-kind=workspace]")
    assert has_element?(projects, "#workbench-project-overview [data-overview-point]", point)
    assert has_element?(projects, "#workbench-project-overview [data-overview-name]", name)
    refute has_element?(projects, ".workbench-composer")

    navigation =
      projects |> element("a#overview-chat-assistant", "Chat with Assistant") |> render_click()

    assert {:error, {:live_redirect, %{to: url}}} = navigation
    assert %URI{path: "/assistant", query: query} = URI.parse(url)
    params = URI.decode_query(query)
    assert %{"wb_project" => ^point, "wb_draft" => draft} = params
    assert draft =~ ~r/\A[0-9a-f]{24}\z/
    refute Map.has_key?(params, "session")

    on_exit(fn ->
      EvoDash.ChatHistory.delete_draft({:workbench, {nil, node(), point, draft}})
    end)

    assert {:ok, assistant, _} = follow_redirect(navigation, conn, url)
    await_project(assistant, point)

    doc = assistant |> render() |> Floki.parse_document!()
    assert [_] = Floki.find(doc, ".workbench-composer")
    assert [_] = Floki.find(doc, "form#chat-form")
    assert Floki.text(Floki.find(doc, @input)) == ""

    assert has_element?(
             assistant,
             "#assistant-surface #{@form}[phx-change=chat_input][phx-submit=send_message]"
           )

    assert has_element?(assistant, "#{@input}:not([disabled])")
    assert has_element?(assistant, "#{@shell} #chat-llm-selection")
    assert has_element?(assistant, "#{@shell} button[type=submit][form=chat-form]", "Send")

    # A WORKSPACE selection's header names it by its display name and titles it
    # by its own point — the member repository path is never the identity.
    assert has_element?(assistant, ~s(#chat-header p[title="#{point}"]), name)

    draft_scope =
      ~s(#{@page}[data-workbench-draft="#{draft}"][data-workbench-draft-project="#{point}"])

    assert has_element?(assistant, draft_scope)

    message = "Draft a plan for <this project>."
    assistant |> form(@form, %{"message" => message}) |> render_change()

    assert has_element?(assistant, @input, message)
    refute has_element?(assistant, "#{@page}[data-workbench-session]")
    refute has_element?(assistant, "#chat-messages", message)

    GenServer.stop(assistant.pid)
    {:ok, reopened, _} = live(recycle(conn), url)
    await_project(reopened, point)

    assert has_element?(reopened, draft_scope)
    assert has_element?(reopened, @input, message)
    refute has_element?(reopened, "#{@page}[data-workbench-session]")
  end

  # One workspace (the top-level unit) over a single real repository, seeded into a
  # PRIVATE VCT instance (see `TaskComposerTest`'s helper): the Assistant's
  # workspace resolution runs in this page's spawn chain, so `EvoDash.VCTScope`
  # reaches the same instance. Returns `{point, display_name}`.
  defp seed_workspace!(root, name) do
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evodash_assistant_workspace")

    dir = Path.join(root, "primary repository")
    File.mkdir!(dir)

    {:ok, link} = EvoGit.VCT.link(dir, name: name)

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => dir, "point" => link.point}], [])

    {workspace.point, name}
  end

  # The page's OWN resolved selection assign: `EvoDashWeb.HomeLive.Workspace`
  # keeps a workspace's POINT in `path` (it is the admission value), so the
  # point is the settled evidence that the draft scope resolved.
  defp await_project(view, project) do
    await_project(view, project, System.monotonic_time(:millisecond) + @async_wait_budget_ms)
  end

  defp await_project(view, project, deadline) do
    %{socket: %{assigns: assigns}} = :sys.get_state(view.pid, @async_wait_budget_ms)

    cond do
      match?(%{path: ^project}, assigns.workspace) ->
        :ok

      assigns.workspace_error ->
        flunk("Could not resolve project draft: #{assigns.workspace_error}")

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Project draft did not resolve")

      true ->
        Process.sleep(@poll_interval_ms)
        await_project(view, project, deadline)
    end
  end
end
