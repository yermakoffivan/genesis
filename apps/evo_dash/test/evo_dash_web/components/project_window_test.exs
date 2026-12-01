# `EvoDashWeb.ProjectWindow` is the PROJECT PICKER, not the settings dialog:
# its `prepare` guard accepts only "create"/"open"/"select", while the settings
# surface is a DIFFERENT component (`#workspace-settings-dialog` /
# `#workbench-project-settings-window`).
defmodule EvoDashWeb.ProjectWindowTest.Harness do
  @moduledoc """
  A minimal LiveView hosting ONLY `EvoDashWeb.ProjectWindow` (id
  `"workbench-project-window-component"`), so the component's `prepare` guard
  can be driven in isolation. Defined ABOVE the case module: `live_isolated/3`
  resolves it at run time.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.ProjectWindow}
      id="workbench-project-window-component"
      assistant_project_context={nil}
      node_id={nil}
      targets={[]}
      statuses={%{}}
    />
    """
  end
end

defmodule EvoDashWeb.ProjectWindowTest do
  @moduledoc """
  Pins the separation between the project picker and the workspace settings
  dialog: a settings-shaped `prepare` payload must not route into ProjectWindow.
  """
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  test "prepare with the settings mode leaves the project window untouched", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, EvoDashWeb.ProjectWindowTest.Harness)

    # Mount is the untouched "create" project picker: the name form is the
    # create-only control, and no error is rendered.
    assert html =~ "Create New Project"
    assert has_element?(view, "#workbench-project-form")
    refute has_element?(view, ".workbench-window-error")

    rendered =
      view
      |> with_target("#workbench-project-window-component")
      |> render_hook("prepare", %{"mode" => "settings"})

    # The guard drops the settings mode: the window keeps its default create
    # mode (no crash, no error, no mode switch).
    assert rendered =~ "Create New Project"
    refute rendered =~ "Open Existing Project"
    refute rendered =~ "Select project"
    assert has_element?(view, "#workbench-project-form")
    refute has_element?(view, ".workbench-window-error")
  end
end
