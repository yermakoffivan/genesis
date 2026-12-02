defmodule EvoDashWeb.Layouts do
  @moduledoc """
  The dashboard document layouts, workbench chrome and routed page frames.
  """

  # zh_CN: EvoX Genesis → "天演 · 启元" (天演 · 啟元)

  use EvoDashWeb, :html

  alias EvoDashWeb.{DraftScope, WorkbenchComponent, WorkbenchContextTitle}
  alias EvoDashWeb.WorkbenchShell.Scope
  import EvoDashWeb.WorkbenchTabRail, only: [tab_rail: 1]
  import EvoDashWeb.WorkbenchSettingsWindow, only: [settings_window: 1]

  embed_templates("layouts/*")

  @doc "The root layout for routed workbench pages."
  def workbench_root(assigns) do
    # Phoenix.Controller passes a plain assigns map to the root layout.
    assigns = Map.put_new(assigns, :__changed__, nil)
    root(assign(assigns, :inner_content, workbench_root_frame(assigns)))
  end

  defp workbench_root_frame(assigns) do
    assigns =
      assign(assigns,
        desktop?: EvoDash.UpdateStatus.desktop?(),
        shell_session: %{
          "locale" => Gettext.get_locale(EvoDashWeb.Gettext),
          "route_scope" => Scope.rendered()
        }
      )

    ~H"""
    <div
      class="flex h-dvh overflow-hidden flex-col bg-base-200 transition-colors duration-300"
      id="app-layout"
      data-desktop={if @desktop?, do: "true"}
      data-workbench-new-task={gettext("New task")}
      data-workbench-new-chat={gettext("New conversation")}
      data-workbench-close={gettext("Close tab")}
      data-workbench-keep-open={gettext("Keep this tab open")}
      data-workbench-next-tab={gettext("Next tab (Alt+Right)")}
      data-workbench-prev-tab={gettext("Previous tab (Alt+Left)")}
      data-workbench-chats={gettext("Conversations")}
    >
      <%!-- LiveViewTest.ClientProxy v1.2.15 picks the first LiveView in DOM order,
           not data-phx-main. Keep the routed root first; assets own the visual order. --%>
      <div id="workbench-page-host" class="contents">{@inner_content}</div>
      <%!-- The independent shell sets its stable root id in mount; the :id
           render option only applies to nested views. --%>
      {live_render(@conn, EvoDashWeb.WorkbenchShell,
        session: @shell_session,
        container: {:div, class: "flex flex-1 flex-col min-h-0 min-w-0"}
      )}
    </div>
    """
  end

  @doc "Renders the page-owned app frame, or a standalone window or onboarding frame."
  attr(:flash, :map, required: true, doc: "the map of flash messages")
  attr(:current_page, :atom, default: nil)
  attr(:config_status, :map, default: nil)
  attr(:simple_nav, :boolean, default: false, doc: "renders without the workbench navigation")
  attr(:current_node, :any, default: nil)
  attr(:current_node_id, :string, default: nil)
  attr(:current_node_name, :string, default: "Local")
  attr(:remote_targets, :list, default: [])
  attr(:connection_statuses, :map, default: %{})
  attr(:workbench_window, :boolean, default: false)
  attr(:workbench_project, :string, default: nil)

  attr(:active_project_path, :string,
    default: nil,
    doc: "the active project/workspace selection used by the GitHub owner"
  )

  attr(:workbench_launch, :map,
    default: %{},
    doc: "the page's LaunchOptions picker bundle forwarded to the GitHub fix flow"
  )

  attr(:workbench_history_scope_pending?, :boolean, default: false)
  attr(:workbench_context_name, :string, default: nil)
  attr(:workbench_title, :string, default: nil)
  attr(:workbench_task, :string, default: nil)
  attr(:workbench_draft, :string, default: nil)
  attr(:workbench_draft_project, :string, default: nil)
  attr(:assistant_project_context, :any, default: nil)

  attr(:workbench_default_draft, :string,
    default: nil,
    doc: "the Assistant draft URL offered by a confirmed project or workspace overview"
  )

  attr(:workbench_new_conversation?, :boolean,
    default: true,
    doc: "when false, omits the scoped New conversation button from the Create menu"
  )

  attr(:workbench_git_project, :string, default: nil)
  attr(:workbench_git_branch, :string, default: nil)
  attr(:workbench_starting_commit, :string, default: nil)
  attr(:running_tasks, :list, default: [])
  attr(:pending_tasks, :list, default: [])
  attr(:current_session_id, :any, default: nil)
  attr(:session_list, :any, default: [])
  attr(:session_list_loading, :boolean, default: false)
  attr(:session_list_error, :any, default: nil)
  attr(:desktop_quit_confirm, :boolean, default: false)
  attr(:update_status, :map, default: nil)
  attr(:guide, :map, default: nil)
  attr(:accent_color, :string, default: "blue")
  attr(:desktop?, :boolean, default: false)
  attr(:os, :atom, default: :unknown)
  slot(:inner_block, required: true)

  def app(%{workbench_window: true} = assigns) do
    ~H"""
    <div
      id="workbench-window-content"
      phx-hook="WorkbenchWindow"
      data-accent-color={@accent_color}
      data-workbench-accent-default={@accent_color}
    >
      <main id="main-content" class="workbench-window-page flex flex-col">
        {render_slot(@inner_block)}
      </main>
      <.flash_group flash={@flash} />
    </div>
    """
  end

  def app(%{simple_nav: true} = assigns) do
    ~H"""
    <div
      class="flex h-dvh overflow-hidden flex-col bg-base-200 transition-colors duration-300"
      id="app-layout"
      data-desktop={if @desktop?, do: "true"}
      data-accent-color={@accent_color}
      data-workbench-accent-default={@accent_color}
    >
      <EvoDashWeb.DesktopTitlebar.titlebar
        :if={@desktop?}
        os={@os}
        current_node_id={@current_node_id}
      />
      <div id="shell-row" class="flex flex-1 min-h-0 min-w-0">
        <div class="workbench-main">
          <div class="workbench-center">
            <div class="workbench-content-stack">
              <.page_content>{render_slot(@inner_block)}</.page_content>
            </div>
          </div>
        </div>
      </div>
      <.configuration_warning
        :if={@config_status && not @config_status.ok?}
        config_status={@config_status}
        current_node_id={@current_node_id}
      />
      <.page_feedback
        flash={@flash}
        desktop_quit_confirm={@desktop_quit_confirm}
        guide={@guide}
        current_node_id={@current_node_id}
      />
    </div>
    """
  end

  def app(assigns) do
    assigns =
      assigns
      |> assign_workbench_target()
      |> assign(:workbench_shell_scope, Scope.token(assigns))

    ~H"""
    <div
      id="workbench-page"
      class="flex flex-1 flex-col min-h-0 min-w-0"
      data-accent-color={@accent_color}
      data-workbench-accent-default={@accent_color}
      data-workbench-node={@current_node_id || ""}
      data-workbench-node-name={if @current_node_id, do: @current_node_name, else: gettext("Local")}
      data-workbench-project={@workbench_project || ""}
      data-workbench-history-scope-pending={if @workbench_history_scope_pending?, do: "true"}
      data-workbench-title={@workbench_title}
      data-workbench-page={@current_page}
      data-workbench-task={@workbench_task}
      data-workbench-session={@current_session_id}
      data-workbench-draft={@workbench_draft}
      data-workbench-draft-project={@workbench_draft_project}
      data-workbench-default-draft={@workbench_default_draft}
      data-workbench-git-branch={@workbench_git_branch}
      data-workbench-starting-commit={@workbench_starting_commit}
      data-workbench-shell-scope={@workbench_shell_scope}
    >
      <.page_content>{render_slot(@inner_block)}</.page_content>

      <%!-- One routed owner supplies the Git pane and Issues dialog. The
           independent chrome only provides their portal destination. --%>
      <.live_component
        module={EvoDashWeb.WorkbenchGitHubOwner}
        id="workbench-github-owner-adapter"
        project={@workbench_project}
        active_project_path={@active_project_path}
        node_id={@current_node_id}
        current_node={@workbench_target}
        targets={@remote_targets}
        statuses={@connection_statuses}
        git_project={@workbench_git_project}
        launch={@workbench_launch}
      />
      <.live_component
        module={EvoDashWeb.ProjectWindow}
        id="workbench-project-window-component"
        assistant_project_context={@assistant_project_context}
        node_id={@current_node_id}
        targets={@remote_targets}
        statuses={@connection_statuses}
      />
      <.page_feedback
        flash={@flash}
        desktop_quit_confirm={@desktop_quit_confirm}
        guide={@guide}
        current_node_id={@current_node_id}
      />
    </div>
    """
  end

  @doc "Renders the persistent workbench chrome from the shell's projected page assigns."
  attr(:current_page, :atom, default: nil)
  attr(:current_node_id, :string, default: nil)
  attr(:remote_targets, :list, default: [])
  attr(:connection_statuses, :map, default: %{})
  attr(:current_session_id, :any, default: nil)
  attr(:session_list, :any, default: [])
  attr(:session_list_loading, :boolean, default: false)
  attr(:session_list_error, :any, default: nil)
  attr(:running_tasks, :list, default: [])
  attr(:pending_tasks, :list, default: [])
  attr(:config_status, :map, default: nil)
  attr(:update_status, :map, default: nil)
  attr(:desktop?, :boolean, default: false)
  attr(:os, :atom, default: :unknown)
  attr(:workbench_project, :string, default: nil)
  attr(:workbench_git_project, :string, default: nil)
  attr(:workbench_context_name, :string, default: nil)
  attr(:workbench_task, :string, default: nil)
  attr(:workbench_history_scope_pending?, :boolean, default: false)
  attr(:workbench_new_conversation?, :boolean, default: true)

  def workbench_chrome(assigns) do
    assigns = assign_workbench_target(assigns)

    assigns
    |> assign(
      workbench_context_title: WorkbenchContextTitle.label(assigns, assigns.workbench_target),
      workbench_git_available?:
        not is_nil(assigns.workbench_target) and
          not is_nil(DraftScope.path(assigns.workbench_git_project))
    )
    |> chrome_frame()
  end

  defp assign_workbench_target(assigns) do
    assign(
      assigns,
      :workbench_target,
      WorkbenchComponent.target(assigns.current_node_id, assigns.connection_statuses)
    )
  end

  slot(:inner_block, required: true)

  defp page_content(assigns) do
    ~H"""
    <div id="main-scroll" class="flex-1 flex flex-col overflow-auto min-w-0 z-0 bg-base-100">
      <%!-- The routed page owns the tray, updater and guide events. --%>
      <div id="desktop-quit-hook" phx-hook="DesktopQuit" class="flex-1 flex flex-col min-w-0 min-h-0">
        <main
          id="main-content"
          class="flex-1 min-h-0 px-4 sm:px-5 lg:px-6 pt-4 pb-4 w-full bg-base-100"
        >
          {render_slot(@inner_block)}
        </main>
      </div>
      <div id="update-status-hook" phx-hook="UpdateStatus" />
      <div id="guide-hook" phx-hook="Guide" />
    </div>
    """
  end

  attr(:config_status, :map, required: true)
  attr(:current_node_id, :string, required: true)

  defp configuration_warning(assigns) do
    ~H"""
    <div class="fixed bottom-4 right-4 z-40 w-[calc(100%-2rem)] max-w-sm animate-fade-in-up">
      <div class="bg-base-100 text-warning rounded-lg shadow-sm border border-warning/30 p-4">
        <div class="flex items-start gap-3">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 mt-0.5" />
          <div class="flex-1 min-w-0">
            <p class="font-semibold text-sm">{gettext("Missing Configuration")}</p>
            <ul class="mt-1 space-y-0.5">
              <%= for line <- EvoDashWeb.ConfigIssues.lines(@config_status) do %>
                <li class="text-xs break-words">{line}</li>
              <% end %>
            </ul>
            <.link
              navigate={with_node_param(~p"/settings", @current_node_id)}
              class="text-xs font-medium underline mt-2 inline-block hover:opacity-80"
            >{gettext("Configure now →")}</.link>
          </div>
          <button
            class="p-1 rounded-md hover:bg-warning/20 transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-standalone"
            aria-label={gettext("Close")}
            onclick="this.closest('.fixed').remove()"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr(:flash, :map, required: true)
  attr(:desktop_quit_confirm, :boolean, required: true)
  attr(:guide, :map, required: true)
  attr(:current_node_id, :string, required: true)

  defp page_feedback(assigns) do
    ~H"""
    <%!-- Desktop tray quit confirm dialog — driven by the DesktopQuit
         on-mount hook (EvoDashWeb.LiveHooks.DesktopQuit) from the Tauri
         shell's tray "Quit Genesis" item. Rendered in the app layout so it
         can appear on ANY page (including Welcome/WelcomeComplete). --%>
    <%= if @desktop_quit_confirm do %>
      <div class="fixed inset-0 z-50 flex items-center justify-center p-4">
        <div class="fixed inset-0 bg-black/50 backdrop-blur-sm" phx-click="desktop_quit_cancelled">
        </div>
        <div class="relative bg-base-100 rounded-xl shadow-2xl border border-base-300 max-w-lg w-full p-5 sm:p-6">
          <div class="flex items-center gap-3 mb-4">
            <.icon name="hero-exclamation-triangle" class="size-5 text-error" />
            <h3 class="text-lg font-semibold">{gettext("Quit Genesis?")}</h3>
          </div>

          <p class="text-sm text-error/80 font-semibold mb-5 leading-relaxed">
            {gettext("This will shut down Genesis. Running tasks will be interrupted.")}
          </p>

          <div class="flex justify-end gap-3 pt-2">
            <button
              type="button"
              class="btn btn-ghost rounded-md px-6"
              phx-click="desktop_quit_cancelled"
            >
              {gettext("Cancel")}
            </button>
            <button
              type="button"
              id="desktop-quit-confirm-btn"
              class="btn btn-error rounded-md px-6 gap-2"
              phx-hook="DesktopQuitConfirm"
            >
              <.icon name="hero-power" class="size-4.5" />
              {gettext("Quit")}
            </button>
          </div>
        </div>
      </div>
    <% end %>

    <%!-- Floating "Genesis Guide" panel — driven by the Guide on-mount hook
         (EvoDashWeb.LiveHooks.Guide) from the core guide_user tool broadcasts.
         Not auto-dismissed on navigation (retention handled by the hook's
         session + the JS highlight re-apply). --%>
    <%= if @guide do %>
      <div
        id="guide-panel"
        class="fixed top-4 right-4 z-50 w-80 max-w-[calc(100vw-2rem)] bg-base-100 border border-base-300 rounded-xl shadow-lg p-4"
      >
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-sparkles" class="w-4 h-4 text-primary-standalone shrink-0" />
          <%!-- 自省智能体向导 — 由运行中的 reflect 任务推送的引导提示 --%>
          <h3 class="text-sm font-semibold flex-1 min-w-0">{gettext("Genesis Guide")}</h3>
          <%= if @guide.dismissible do %>
            <%!-- 关闭向导提示 --%>
            <button
              type="button"
              class="p-1 rounded-md hover:bg-base-200 transition-colors shrink-0"
              phx-click="guide_dismissed"
              aria-label={gettext("Dismiss guide")}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </button>
          <% end %>
        </div>
        <p class="text-sm text-base-content/70 leading-relaxed">{@guide.message}</p>
        <%= if is_binary(@guide.page) do %>
          <div class="mt-3">
            <.link
              navigate={with_node_param(@guide.page, @current_node_id)}
              class="btn btn-primary btn-sm"
            >
              <%!-- 跳转到引导指向的页面 --%>
              {gettext("Go")}
            </.link>
          </div>
        <% end %>
      </div>
    <% end %>

    <.flash_group flash={@flash} />
    """
  end

  slot(:inner_block, required: true)

  defp page_content(assigns) do
    ~H"""
    <div id="main-scroll" class="flex-1 flex flex-col overflow-auto min-w-0 z-0 bg-base-100">
      <%!-- The routed page owns the tray, updater and guide events. --%>
      <div id="desktop-quit-hook" phx-hook="DesktopQuit" class="flex-1 flex flex-col min-w-0 min-h-0">
        <main
          id="main-content"
          class="flex-1 min-h-0 px-4 sm:px-5 lg:px-6 pt-4 pb-4 w-full bg-base-100"
        >
          {render_slot(@inner_block)}
        </main>
      </div>
      <div id="update-status-hook" phx-hook="UpdateStatus" />
      <div id="guide-hook" phx-hook="Guide" />
    </div>
    """
  end

  attr(:config_status, :map, required: true)
  attr(:current_node_id, :string, required: true)

  defp configuration_warning(assigns) do
    ~H"""
    <div class="fixed bottom-4 right-4 z-40 w-[calc(100%-2rem)] max-w-sm animate-fade-in-up">
      <div class="bg-base-100 text-warning rounded-lg shadow-sm border border-warning/30 p-4">
        <div class="flex items-start gap-3">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 mt-0.5" />
          <div class="flex-1 min-w-0">
            <p class="font-semibold text-sm">{gettext("Missing Configuration")}</p>
            <ul class="mt-1 space-y-0.5">
              <%= for line <- EvoDashWeb.ConfigIssues.lines(@config_status) do %>
                <li class="text-xs break-words">{line}</li>
              <% end %>
            </ul>
            <.link
              navigate={with_node_param(~p"/settings", @current_node_id)}
              class="text-xs font-medium underline mt-2 inline-block hover:opacity-80"
            >{gettext("Configure now →")}</.link>
          </div>
          <button
            class="p-1 rounded-md hover:bg-warning/20 transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-standalone"
            aria-label={gettext("Close")}
            onclick="this.closest('.fixed').remove()"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr(:flash, :map, required: true)
  attr(:desktop_quit_confirm, :boolean, required: true)
  attr(:guide, :map, required: true)
  attr(:current_node_id, :string, required: true)

  defp page_feedback(assigns) do
    ~H"""
    <%!-- Desktop tray quit confirm dialog — driven by the DesktopQuit
         on-mount hook (EvoDashWeb.LiveHooks.DesktopQuit) from the Tauri
         shell's tray "Quit Genesis" item. Rendered in the app layout so it
         can appear on ANY page (including Welcome/WelcomeComplete). --%>
    <%= if @desktop_quit_confirm do %>
      <div class="fixed inset-0 z-50 flex items-center justify-center p-4">
        <div class="fixed inset-0 bg-black/50 backdrop-blur-sm" phx-click="desktop_quit_cancelled">
        </div>
        <div class="relative bg-base-100 rounded-xl shadow-2xl border border-base-300 max-w-lg w-full p-5 sm:p-6">
          <div class="flex items-center gap-3 mb-4">
            <.icon name="hero-exclamation-triangle" class="size-5 text-error" />
            <h3 class="text-lg font-semibold">{gettext("Quit Genesis?")}</h3>
          </div>

          <p class="text-sm text-error/80 font-semibold mb-5 leading-relaxed">
            {gettext("This will shut down Genesis. Running tasks will be interrupted.")}
          </p>

          <div class="flex justify-end gap-3 pt-2">
            <button
              type="button"
              class="btn btn-ghost rounded-md px-6"
              phx-click="desktop_quit_cancelled"
            >
              {gettext("Cancel")}
            </button>
            <button
              type="button"
              id="desktop-quit-confirm-btn"
              class="btn btn-error rounded-md px-6 gap-2"
              phx-hook="DesktopQuitConfirm"
            >
              <.icon name="hero-power" class="size-4.5" />
              {gettext("Quit")}
            </button>
          </div>
        </div>
      </div>
    <% end %>

    <%!-- Floating "Genesis Guide" panel — driven by the Guide on-mount hook
         (EvoDashWeb.LiveHooks.Guide) from the core guide_user tool broadcasts.
         Not auto-dismissed on navigation (retention handled by the hook's
         session + the JS highlight re-apply). --%>
    <%= if @guide do %>
      <div
        id="guide-panel"
        class="fixed top-4 right-4 z-50 w-80 max-w-[calc(100vw-2rem)] bg-base-100 border border-base-300 rounded-xl shadow-lg p-4"
      >
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-sparkles" class="w-4 h-4 text-primary-standalone shrink-0" />
          <%!-- 自省智能体向导 — 由运行中的 reflect 任务推送的引导提示 --%>
          <h3 class="text-sm font-semibold flex-1 min-w-0">{gettext("Genesis Guide")}</h3>
          <%= if @guide.dismissible do %>
            <%!-- 关闭向导提示 --%>
            <button
              type="button"
              class="p-1 rounded-md hover:bg-base-200 transition-colors shrink-0"
              phx-click="guide_dismissed"
              aria-label={gettext("Dismiss guide")}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </button>
          <% end %>
        </div>
        <p class="text-sm text-base-content/70 leading-relaxed">{@guide.message}</p>
        <%= if is_binary(@guide.page) do %>
          <div class="mt-3">
            <.link
              navigate={with_node_param(@guide.page, @current_node_id)}
              class="btn btn-primary btn-sm"
            >
              <%!-- 跳转到引导指向的页面 --%>
              {gettext("Go")}
            </.link>
          </div>
        <% end %>
      </div>
    <% end %>

    <.flash_group flash={@flash} />
    """
  end

  # The sidebar drawer's close control. It must stay INSIDE <aside id="sidebar">
  # and keep its id: the SidebarCollapse hook focuses `#sidebar-mobile-close`
  # and delegates drawer clicks to the closest match.
  defp sidebar_mobile_close(assigns) do
    ~H"""
    <button
      id="sidebar-mobile-close"
      type="button"
      class="workbench-icon-button shrink-0"
      aria-label={gettext("Close")}
    >
      <.icon name="hero-x-mark" class="size-5" />
    </button>
    """
  end

  attr(:navigate, :string, required: true)
  attr(:current, :boolean, default: false)
  attr(:icon, :string, required: true)
  attr(:data_nav, :string, default: nil, doc: "optional data-nav marker on the link")

  attr(:notification, :atom,
    default: nil,
    doc: "a phase atom (:available, :ready) that renders a notification dot at the right edge"
  )

  slot(:inner_block, required: true)

  defp sidebar_nav_link(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      class={[
        "flex items-center gap-3 px-3 py-2 min-h-[var(--row-h)] rounded-lg text-sm font-medium transition-colors duration-200 w-full focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-standalone",
        @current && "bg-primary/10 text-primary-standalone",
        !@current &&
          "text-base-content/80 hover:bg-base-300/70 hover:text-base-content"
      ]}
      aria-current={if @current, do: "page", else: false}
      data-nav={@data_nav}
    >
      <.icon
        name={@icon}
        class={
        "size-5 transition-colors " <>
        if(@current, do: "text-primary-standalone", else: "text-base-content/60")
      }
      />
      <span class="sidebar-label">{render_slot(@inner_block)}</span>
      <%= if @notification do %>
        <span
          class={["ml-auto w-2.5 h-2.5 rounded-full shrink-0", update_notification_dot(@notification)]}
          title={
            if @notification == :ready,
              do: gettext("Update ready to install"),
              else: gettext("Update available")
          }
        ></span>
      <% end %>
    </.link>
    """
  end

  # Tailwind color class for the System sidebar item's update notification dot:
  # :available → static warning amber, :ready → success with a ping animation
  # (token family — mirrors Helpers.task_status_dot_class/1). Any other phase
  # renders no dot.
  defp update_notification_dot(:available), do: "bg-warning"
  defp update_notification_dot(:ready), do: "bg-success animate-ping"
  defp update_notification_dot(_), do: "bg-base-content/40"

  # Notification phase for the System nav link: nil unless the update status
  # phase is :available (amber dot) or :ready (blue ping dot).
  defp update_status_notification(%{phase: phase}) when phase in [:available, :ready], do: phase
  defp update_status_notification(_), do: nil

  @doc """
  Maps current page atom to its route path.
  """
  def current_page(:dashboard), do: "/projects"
  def current_page(:project_settings), do: "/projects/settings"
  def current_page(:phx_dashboard), do: "/dashboard"
  def current_page(:agents), do: "/agents"
  def current_page(:tasks), do: "/tasks"
  def current_page(:processes), do: "/processes"
  def current_page(:settings), do: "/settings"
  def current_page(:system), do: "/system"
  def current_page(:assistant), do: "/assistant"
  def current_page(:review), do: "/review/:task_id"
  def current_page(:welcome), do: "/welcome"

  @doc """
  Shows the flash group with standard titles and content.
  """
  attr(:flash, :map, required: true, doc: "the map of flash messages")
  attr(:id, :string, default: "flash-group", doc: "the optional id of flash container")

  def flash_group(assigns) do
    ~H"""
    <div
      id={@id}
      aria-live="polite"
      class="fixed top-4 right-4 z-[60] flex flex-col gap-2 w-80 sm:w-96 pointer-events-none"
    >
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:success} flash={@flash} />
      <.flash kind={:error} flash={@flash} />
      <.flash kind={:warning} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin inline" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin inline" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="relative flex p-1 bg-base-300 rounded-full ring-1 ring-base-content/10 shadow-inner overflow-hidden">
      <!-- Background slider -->
      <div class="absolute inset-y-1 left-1 w-9 rounded-full bg-base-100 shadow transition-transform duration-300 ease-out z-0
        [[data-theme-mode=light]_&]:translate-x-9
        [[data-theme-mode=dark]_&]:translate-x-[4.5rem]" />

      <button
        class="relative z-10 p-2 w-9 h-8 flex items-center justify-center rounded-full text-base-content/70 hover:bg-base-300 transition-colors"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        title={gettext("System theme")}
      >
        <.icon name="hero-computer-desktop-micro" class="w-4 h-4" />
      </button>

      <button
        class="relative z-10 p-2 w-9 h-8 flex items-center justify-center rounded-full text-base-content/70 hover:text-base-content transition-colors"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        title={gettext("Light theme")}
      >
        <.icon name="hero-sun-micro" class="w-4 h-4" />
      </button>

      <button
        class="relative z-10 p-2 w-9 h-8 flex items-center justify-center rounded-full text-base-content/70 hover:text-base-content transition-colors"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        title={gettext("Dark theme")}
      >
        <.icon name="hero-moon-micro" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  @doc """
  Returns the list of supported languages as `{code, name}` tuples.
  Shared between `language_selector/1` and the welcome modal language switcher.
  """
  def supported_languages do
    [
      {"en", "English"},
      {"ar", "العربية"},
      {"de", "Deutsch"},
      {"zh_CN", "中文 (简体)"},
      {"zh_HK", "中文 (繁體)"},
      {"ja", "日本語"},
      {"es", "español"},
      {"ru", "русский"},
      {"pt", "português"},
      {"id", "Bahasa Indonesia"},
      {"ko", "한국어"},
      {"th", "ภาษาไทย"},
      {"vi", "Tiếng Việt"},
      {"fr", "Français"},
      {"it", "Italiano"}
    ]
  end

  @doc """
  Provides a language/locale selector dropdown with globe icon button.
  """
  attr(:drop_up, :boolean, default: false)

  def language_selector(assigns) do
    locale = Gettext.get_locale(EvoDashWeb.Gettext)
    languages = supported_languages()

    assigns = assign(assigns, :locale, locale)
    assigns = assign(assigns, :languages, languages)

    ~H"""
    <details class={["dropdown", !@drop_up && "dropdown-end", @drop_up && "dropdown-top"]}>
      <summary
        class="btn btn-sm btn-ghost btn-circle rounded-full hover:bg-base-300 transition-colors"
        title={gettext("Change language")}
      >
        <.icon name="hero-language" class="size-5" />
      </summary>
      <div class={[
        "dropdown-content",
        (@drop_up && "mb-2") || "mt-2",
        "z-50 w-56 rounded-xl border border-base-200 bg-base-100/95 backdrop-blur-md shadow-xl p-2"
      ]}>
        <div class="max-h-48 overflow-y-auto flex flex-col gap-0.5">
          <button
            :for={{code, name} <- @languages}
            class={[
              "flex items-center gap-3 w-full px-3 py-2.5 rounded-lg text-sm font-medium transition-colors cursor-pointer",
              @locale == code &&
                "bg-primary/10 text-primary-standalone",
              @locale != code &&
                "hover:bg-base-200 text-base-content/80"
            ]}
            phx-click={JS.dispatch("phx:set-locale", detail: %{locale: code})}
          >
            <span class="flex-1 text-left">{name}</span>
            <.icon
              :if={@locale == code}
              name="hero-check-solid"
              class="size-4 text-primary-standalone shrink-0"
            />
          </button>
        </div>
      </div>
    </details>
    """
  end
end
