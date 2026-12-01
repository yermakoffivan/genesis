defmodule EvoDashWeb.WorkbenchSettingsWindow do
  @moduledoc """
  The workbench shell's standalone Settings window: a `<dialog>` whose panel is
  an iframe the Workbench hook drives, so Settings opens as a window instead of
  navigating the main view.
  It lives here so `EvoDashWeb.Layouts` only has to mount it.
  """
  use EvoDashWeb, :html

  attr(:simple_nav, :boolean,
    default: false,
    doc: "when true, the page renders without the workbench shell, so the window is omitted"
  )

  def settings_window(assigns) do
    ~H"""
    <dialog
      :if={!@simple_nav}
      id="workbench-settings-window"
      class="workbench-window workbench-settings-window"
      aria-labelledby="workbench-settings-window-title"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <h2 id="workbench-settings-window-title" class="sr-only">{gettext("Settings")}</h2>
      <button
        type="button"
        class="workbench-icon-button workbench-settings-close"
        data-workbench-close-window
        aria-label={gettext("Close")}
      >
        <.icon name="hero-x-mark" class="size-5" />
      </button>
      <div id="workbench-settings-window-panel" phx-update="ignore">
        <iframe
          id="workbench-settings-frame"
          title={gettext("Settings")}
          referrerpolicy="same-origin"
        ></iframe>
      </div>
    </dialog>
    """
  end
end
