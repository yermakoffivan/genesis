defmodule EvoDashWeb.ProjectWindowTest.Harness do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.ProjectWindow}
      id="workbench-project-window-component"
      assistant_project_context={{nil, "picker-chat"}}
      node_id={nil}
      targets={[]}
      statuses={%{}}
    />
    """
  end
end

defmodule EvoDashWeb.ProjectWindowTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectWindowTest.Harness

  @window "#workbench-project-window"
  @component "#workbench-project-window-component"
  @title "#{@window} #workbench-project-window-title"
  @create_form "#{@window} #workbench-project-form"
  @location_form "#{@window} #project-location-form"
  @path_form "#{@window} #project-picker-path-form"
  @open_button "#{@window} button[phx-click=open]"
  @async_timeout 30_000

  test "the workbench keeps the project picker without a settings modal or legacy settings trigger",
       %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("project_window_config")
    EvoDash.Test.IsolatedVCT.isolate!()
    EvoGit.Config.VersionState.complete_onboarding()

    repo = temp_directory!()
    assert {:ok, link} = EvoGit.VCT.link(repo, name: "picker repo")

    assert {:ok, workspace} =
             EvoGit.VCT.create_workspace(
               "Picker Workspace",
               nil,
               [%{"path" => repo, "point" => link.point}],
               []
             )

    conn = get(conn, ~p"/projects?#{%{project: workspace.point}}")
    document = conn |> html_response(200) |> Floki.parse_document!()

    # The routed LiveView and the workbench shell are sibling roots.
    assert [shell] = Floki.find(document, "#workbench-shell")

    assert [_] =
             Floki.find(
               shell,
               ~s(a.workbench-project-link[aria-current=page][data-workbench-project-point="#{workspace.point}"])
             )

    assert Floki.find(shell, "button[data-workbench-project-window=create]") != []
    assert Floki.find(shell, "button[data-workbench-project-window=open]") != []

    # Check both roots, including the former opt-in to the hook's settings prepare dispatch.
    legacy_settings =
      "#workspace-settings-dialog, #workbench-project-settings-window, " <>
        "[data-workbench-project-window=settings]"

    assert Floki.find(document, legacy_settings) == []

    {:ok, view, _html} = live(conn)

    assert has_element?(view, "#{@component} dialog#{@window}")
    assert has_element?(view, @create_form)
    refute has_element?(view, legacy_settings)
  end

  test "only create keeps a name form when switching picker modes", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, Harness)

    assert has_element?(view, @title, "Create New Workspace")
    assert has_element?(view, "#{@create_form}[phx-change=name_project][phx-submit=submit]")
    assert has_element?(view, "#{@location_form}[phx-change=select_location]")
    assert has_element?(view, "#{@window} [data-workbench-close-window]", "Cancel")

    assert has_element?(
             view,
             "#{@window} button[form=workbench-project-form][disabled]",
             "Create"
           )

    refute has_element?(view, @path_form)

    prepare(view, "create")
    assert has_element?(view, "#{@path_form}[phx-submit=browse_path]")
    view |> form(@create_form, %{"name" => "Unsaved project"}) |> render_change()

    assert has_element?(
             view,
             ~s(#{@create_form} #workbench-project-name[value="Unsaved project"])
           )

    prepare(view, "open")
    assert has_element?(view, @title, "Open Existing Workspace")
    refute has_element?(view, @create_form)
    assert has_element?(view, @location_form)

    browse(view, "relative-directory")
    assert has_element?(view, "#{@window} [role=alert]", "Enter a full directory path.")

    dir = temp_directory!()
    browse(view, dir)
    assert has_element?(view, "#{@window} .project-picker-path", dir)
    assert has_element?(view, "#{@open_button}:not([disabled])", "Open workspace")
    refute has_element?(view, "#{@window} [role=alert]")

    prepare(view, "create")
    assert has_element?(view, @title, "Create New Workspace")
    assert has_element?(view, ~s(#{@create_form} #workbench-project-name[value=""]))
    refute has_element?(view, @open_button)
  end

  test "assistant selection keeps the path form but locks the current location", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, Harness)

    prepare(view, "select")

    assert has_element?(view, @title, "Select workspace")
    assert has_element?(view, "#{@location_form} select#project-location[disabled]")
    assert has_element?(view, @path_form)
    assert has_element?(view, @open_button, "Select workspace")
    refute has_element?(view, @create_form)
  end

  defp temp_directory! do
    dir =
      Path.join(System.tmp_dir!(), "project_window_#{System.pid()}_#{System.unique_integer()}")

    File.mkdir_p!(dir)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)
    dir
  end

  defp prepare(view, mode) do
    view |> with_target(@component) |> render_hook("prepare", %{"mode" => mode})
    render_async(view, @async_timeout)
  end

  defp browse(view, path) do
    view |> form(@path_form, %{"path" => path}) |> render_submit()
    render_async(view, @async_timeout)
  end
end
