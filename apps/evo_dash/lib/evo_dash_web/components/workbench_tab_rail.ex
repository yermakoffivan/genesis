defmodule EvoDashWeb.WorkbenchTabRail do
  @moduledoc """
  The workbench top bar's tab rail: the context title, the hook-owned tab
  strip, the Create menu and the rail-end overflow menu.
  It lives here so `EvoDashWeb.Layouts` only has to list the top bar's
  controls; the markup and the assign semantics are unchanged.
  """
  use EvoDashWeb, :html

  attr(:context_title, :string,
    default: nil,
    doc: "the current project/workspace title rendered before the tab strip"
  )

  attr(:project, :string,
    default: nil,
    doc: "the active project path, gating the Create menu's task/conversation rows"
  )

  attr(:target, :atom,
    default: nil,
    doc: "the active node target, gating the Create menu's task/conversation rows"
  )

  attr(:node_id, :string,
    default: nil,
    doc: "the active node id forwarded to the workbench navigation hrefs"
  )

  attr(:new_conversation?, :boolean,
    default: true,
    doc: "when false, omits the scoped New conversation button from the Create menu"
  )

  def tab_rail(assigns) do
    ~H"""
    <div class="workbench-tab-rail">
      <span
        :if={@context_title}
        class="workbench-context-title min-w-0 max-w-1/3 truncate text-sm font-semibold"
        title={@context_title}
      >{@context_title}</span>
      <div
        id="workbench-tabs"
        class="workbench-tabs"
        phx-update="ignore"
        role="navigation"
        aria-label={gettext("Open tabs — Alt+Left / Alt+Right cycles tabs")}
      >
      </div>
      <details
        id="workbench-create"
        class="workbench-create"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary
          id="workbench-create-toggle"
          class="workbench-icon-button"
          aria-label={gettext("Create")}
          title={gettext("Create")}
        >
          <.icon name="hero-plus" class="size-5" />
        </summary>
        <div class="workbench-create-menu">
          <%= if @project && @target do %>
            <.link
              navigate={
                EvoDashWeb.WorkbenchComponent.navigation_path("/projects", @node_id,
                  project: @project,
                  wb_task: "1"
                )
              }
              class="workbench-row"
              data-workbench-new-task
            >
              <.icon name="hero-clipboard-document" class="size-4 shrink-0" />
              {gettext("New task")}
            </.link>
            <button
              :if={@new_conversation?}
              type="button"
              class="workbench-row"
              data-workbench-new-conversation
            >
              <.icon name="hero-chat-bubble-left" class="size-4 shrink-0" />
              {gettext("New conversation")}
            </button>
          <% else %>
            <button
              type="button"
              class="workbench-row"
              data-workbench-project-window="create"
            >
              <.icon name="hero-plus" class="size-4 shrink-0" />
              {gettext("Create New Workspace")}
            </button>
            <button type="button" class="workbench-row" data-workbench-project-window="open">
              <.icon name="hero-folder-open" class="size-4 shrink-0" />
              {gettext("Open Existing Workspace")}
            </button>
          <% end %>
        </div>
      </details>
      <details
        id="workbench-tabs-overflow"
        class="workbench-tab-overflow"
        phx-update="ignore"
        hidden
      >
        <summary
          class="workbench-icon-button"
          aria-label={gettext("All open tabs")}
          title={gettext("All open tabs")}
        >
          <.icon name="hero-ellipsis-horizontal" class="size-5" />
        </summary>
        <div id="workbench-tabs-overflow-list" class="workbench-create-menu"></div>
      </details>
    </div>
    """
  end
end
