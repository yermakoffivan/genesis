defmodule EvoDashWeb.WorkspaceSettingsComponent do
  @moduledoc """
  The ONE workspace (= project) settings editor, as a SELF-CONTAINED
  LiveComponent (`docs/workspace-model.md` §1: a project IS a workspace).

  It owns the whole editor state machine for one workspace — the display
  `name`/`description` drafts, the ORDERED member repository roster, the
  primary member's `genesis.toml`/worktree-script/dev command facts and the
  member-add directory picker — so every host shares ONE implementation, and
  it talks to the store ONLY through the pure helpers
  (`EvoDashWeb.ProjectsLive.Workspace`, `…WorkspaceEdit`, `…Project`,
  `…Commands`).

  Two mounts share this ONE component:
    * `EvoDashWeb.Layouts.app/1` mounts it GLOBALLY as the
      `#workspace-settings-dialog` `<dialog>` (every page, `dialog?={true}`);
    * the /projects composer mounts it INLINE (`dialog?={false}`) inside its
      own Project Settings disclosure.
  The parent opens it by pushing `prepare` with the workspace `point`
  (`pushEventTo("#workspace-settings-dialog", "prepare", …)`); `mount/1`
  performs NO I/O, so the global mount is free on every page.

  Everything expensive is OFF-PROCESS: one `:load` async pass reads the
  roster entry plus the primary member's config, `:save` runs one
  `WorkspaceEdit` mutation and `:command` runs one dev command. Every async
  value embeds the `{seq, node, point}` generation it was started for and a
  stale answer is DROPPED, so a rapid `prepare` for A then B never renders A.

  When mounted by a parent that wants a reload signal, the `notify` assign
  names a message tag: after a SUCCESSFUL mutation the component sends
  `{tag, node, point}` to the LiveView process. The global dialog leaves it
  nil.
  """
  use EvoDashWeb, :live_component

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.ProjectsLive.Commands
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoDashWeb.ProjectsLive.WorkspaceEdit

  # The member-add row's picker id — matches the `data-picker-id` of the
  # "Browse…" button in `ProjectComponents.ProjectSettings.body/1`.
  @picker_id "workspace_member"
  # A native dialog may legitimately stay open for minutes; the worker that
  # waits for its reply gives up after this long (the button is re-armed by
  # the JS hook only when a result event arrives, so the wait must be long).
  @picker_timeout_ms 300_000
  # Assigns LiveView owns on a component socket: assigning them back raises.
  @non_assignable [:__changed__, :myself, :socket, :uploads, :streams, :flash]

  # ---------------------------------------------------------------------------
  # Defaults — ONE place, applied by mount/1, update/2 AND render/1
  # ---------------------------------------------------------------------------

  @doc """
  Every assign this component reads, with its safe default.

  `remote` is DERIVED (`node_id != nil`) and `node` falls back to `node()`;
  both derivations happen in `derive/1` so a parent-supplied value still wins.
  `render/1` re-applies this table because the layout suites render
  `EvoDashWeb.Layouts.app/1` through `render_component/2` — a DEAD render,
  where `update/2` may not run.
  """
  def defaults do
    %{
      # parent-supplied
      node: node(),
      node_id: nil,
      point: nil,
      dialog?: false,
      notify: nil,
      platform: platform(),
      tauri_detected: EvoDash.UpdateStatus.desktop?(),
      remote: nil,
      # component-owned editor state
      workspace: nil,
      name_input: nil,
      description_input: nil,
      member_input: "",
      project_root: nil,
      project_config: nil,
      worktree_script: nil,
      commands: %{},
      saving: nil,
      loading: false,
      prepared?: false,
      error: nil,
      load_error: nil,
      picker_error: nil,
      picker_unavailable: nil,
      seq: 0,
      save_seq: 0,
      command_seq: 0
    }
  end

  @doc false
  def with_defaults(assigns) when is_map(assigns) do
    assigns
    |> then(fn assigns ->
      Enum.reduce(defaults(), assigns, fn {key, default}, acc ->
        case Map.fetch(acc, key) do
          {:ok, _value} -> acc
          :error -> Map.put(acc, key, default)
        end
      end)
    end)
    |> derive()
  end

  defp apply_defaults(socket) do
    socket =
      Enum.reduce(defaults(), socket, fn {key, default}, acc ->
        assign_new(acc, key, fn -> default end)
      end)

    assign(socket, derive(Map.take(socket.assigns, [:node, :node_id, :remote])))
  end

  # The two DERIVED defaults: a nil `node` means the local BEAM node (the
  # layout hands over `@current_node`, which is nil on an unconnected render),
  # and `remote` defaults to "a node id was given".
  defp derive(%{node: nil} = assigns), do: derive(Map.put(assigns, :node, node()))

  defp derive(%{remote: nil} = assigns),
    do: derive(Map.put(assigns, :remote, not is_nil(assigns.node_id)))

  defp derive(assigns), do: assigns

  defp platform do
    case :os.type() do
      {:win32, _} -> "windows"
      {:unix, :darwin} -> "macos"
      _ -> "linux"
    end
  end

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @impl true
  def mount(socket) do
    # NO I/O here: the global layout mount must stay free on every page.
    {:ok, apply_defaults(socket)}
  end

  @impl true
  def update(assigns, socket) do
    previous_point = socket.assigns[:point]

    socket =
      socket
      |> assign(Map.drop(assigns, @non_assignable))
      |> apply_defaults()
      |> maybe_picker_unavailable(Map.get(assigns, :picker_unavailable))

    socket =
      case Map.get(assigns, :point) do
        point when is_binary(point) and point != "" ->
          if point == previous_point, do: socket, else: prepare(socket, point)

        _ ->
          socket
      end

    {:ok, socket}
  end

  # A picker worker reports "the dialog could not open" through `send_update`;
  # the event is pushed ONCE (the assign is cleared so a later parent
  # re-render cannot push it again).
  defp maybe_picker_unavailable(socket, picker_id)
       when is_binary(picker_id) and picker_id != "" do
    socket
    |> push_event("picker_result:#{picker_id}", %{unavailable: true})
    |> assign(:picker_unavailable, nil)
    |> assign(:picker_error, picker_unavailable_hint())
  end

  defp maybe_picker_unavailable(socket, _picker_id), do: socket

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = with_defaults(assigns)

    body_assigns =
      Map.take(assigns, [
        :myself,
        :workspace,
        :name_input,
        :description_input,
        :member_input,
        :saving,
        :project_root,
        :project_config,
        :worktree_script,
        :commands,
        :tauri_detected,
        :platform,
        :remote,
        :point,
        :error,
        :load_error,
        :picker_error
      ])

    # `assign/3` (not `Map.put/3`) so change tracking marks :body_assigns dirty
    # whenever the derived body state differs; a raw Map.put leaves the
    # `<%= if @dialog? do %>` slot thinking nothing changed and the diff is skipped.
    assigns = assign(assigns, :body_assigns, body_assigns)

    ~H"""
    <div id={@id}>
      <%= if @dialog? do %>
        <dialog
          id="workbench-project-settings-window"
          class="workbench-window workbench-project-settings-window"
          aria-labelledby="workbench-project-settings-window-title"
          phx-mounted={JS.ignore_attributes("open")}
        >
          <header class="workbench-window-header">
            <h2 id="workbench-project-settings-window-title">
              <%!-- zh_CN: 项目设置 = project/workspace settings editor --%>
              {gettext("Project settings")}
            </h2>
            <button
              type="button"
              class="workbench-icon-button"
              data-workbench-close-window
              aria-label={gettext("Close")}
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </header>
          <div class="workbench-window-body">
            <%!-- The BODY mounts only once `prepare` arrives: the chrome is on
                 every page, so a host page that renders its own inline editor
                 (the /projects composer) must never carry this markup twice —
                 the shared body's element ids and its HTML comments would
                 collide. `prepare` runs before the hook calls `showModal/0`. --%>
            <.editor :if={@prepared?} {@body_assigns} />
          </div>
        </dialog>
      <% else %>
        <%!-- Inline mount (the /projects composer's own disclosure): the body is
             rendered UNWRAPPED so it drops straight into that block. --%>
        <.editor {@body_assigns} />
      <% end %>
    </div>
    """
  end

  # The settings body itself: the dismissible mutation-error alert, an optional
  # load-error alert, the picker hint, then the ONE shared markup source
  # (`ProjectComponents.ProjectSettings.body/1`).
  # `target={@myself}` routes every event the body fires back to THIS
  # component instead of the host page.
  defp editor(assigns) do
    ~H"""
    <div
      :if={@error}
      id="workspace-settings-error"
      role="alert"
      class="alert alert-error rounded-lg shadow-sm items-start text-sm mb-2"
    >
      <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
      <p class="min-w-0 flex-1 break-words">{@error}</p>
      <button
        type="button"
        class="rounded-md text-current/70 hover:text-current shrink-0"
        phx-click="dismiss_workspace_error"
        phx-target={@myself}
        aria-label={gettext("Dismiss")}
      >
        <.icon name="hero-x-mark" class="size-5" />
      </button>
    </div>
    <p
      :if={@load_error}
      id="workspace-settings-load-error"
      role="alert"
      class="text-sm text-error bg-error/10 border border-error/30 rounded-lg px-2.5 py-2 mb-2"
    >
      {@load_error}
    </p>
    <p :if={@picker_error} id="workspace-settings-picker-hint" class="text-xs text-warning mb-2">
      {@picker_error}
    </p>
    <EvoDashWeb.ProjectComponents.project_settings_body
      target={@myself}
      workspace={@workspace}
      workspace_name_input={@name_input}
      workspace_description_input={@description_input}
      workspace_member_input={@member_input}
      workspace_saving={@saving}
      project_root={@project_root}
      project_config={@project_config}
      worktree_script={@worktree_script}
      commands={@commands}
      tauri_detected={@tauri_detected}
      platform={@platform}
      remote={@remote}
      active_project={@point}
    />
    """
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("prepare", params, socket) do
    # Only the point matters: a caller may also send a "mode" key (the page's
    # old dialog protocol did), which is deliberately ignored.
    {:noreply, prepare(socket, prepared_point(params))}
  end

  def handle_event("dismiss_workspace_error", _params, socket) do
    {:noreply, assign(socket, :error, nil)}
  end

  def handle_event(
        "workspace_details_input",
        %{"name" => name} = params,
        socket
      ) do
    {:noreply,
     assign(socket,
       name_input: name,
       description_input: Map.get(params, "description")
     )}
  end

  def handle_event("workspace_details_input", _params, socket), do: {:noreply, socket}

  def handle_event("save_workspace_details", _params, socket) do
    point = socket.assigns.point
    entry = socket.assigns.workspace

    if usable_point?(point) and not is_nil(entry) do
      current = Workspace.display_name(entry, point)
      name = socket.assigns.name_input || current
      description = socket.assigns.description_input || text_of(Map.get(entry, :description))

      {:noreply,
       spawn_save(socket, :details, fn node ->
         WorkspaceEdit.save_details(node, point, name, description, current)
       end)}
    else
      {:noreply, put_error(socket, gettext("Select a project first."))}
    end
  end

  def handle_event("workspace_member_input", %{"member" => value}, socket) do
    {:noreply, assign(socket, :member_input, value)}
  end

  def handle_event("workspace_member_input", _params, socket), do: {:noreply, socket}

  def handle_event("add_workspace_member", _params, socket) do
    point = socket.assigns.point

    if usable_point?(point) do
      value = socket.assigns.member_input || ""

      {:noreply,
       spawn_save(socket, :add_member, fn node -> WorkspaceEdit.add_member(node, point, value) end)}
    else
      {:noreply, put_error(socket, gettext("Select a project first."))}
    end
  end

  def handle_event("remove_workspace_member", %{"member-id" => member_id}, socket)
      when is_binary(member_id) and member_id != "" do
    point = socket.assigns.point

    if usable_point?(point) do
      {:noreply,
       spawn_save(socket, :remove_member, fn node ->
         WorkspaceEdit.remove_member(node, point, member_id)
       end)}
    else
      {:noreply, put_error(socket, gettext("Select a project first."))}
    end
  end

  def handle_event("remove_workspace_member", _params, socket), do: {:noreply, socket}

  def handle_event(
        "move_workspace_member",
        %{"member-id" => member_id, "direction" => direction},
        socket
      )
      when is_binary(member_id) and member_id != "" and direction in ["up", "down"] do
    point = socket.assigns.point
    entry = socket.assigns.workspace

    if usable_point?(point) and not is_nil(entry) do
      ids = Workspace.ordered_member_ids(entry)

      {:noreply,
       spawn_save(socket, :reorder, fn node ->
         WorkspaceEdit.move_member(node, point, member_id, direction, ids)
       end)}
    else
      {:noreply, put_error(socket, gettext("Select a project first."))}
    end
  end

  def handle_event("move_workspace_member", _params, socket), do: {:noreply, socket}

  # The dev-command Run button lives INSIDE the settings body, so `phx-target`
  # routes it here. `Commands.run/2` can block for up to 30 s: it never runs in
  # this process, it runs in the `:command` async task.
  def handle_event("run_command", %{"command" => command}, socket) do
    case Commands.lookup(socket.assigns.commands, command) do
      nil ->
        {:noreply, put_error(socket, gettext("Command not found: %{command}", command: command))}

      cmd_string ->
        seq = socket.assigns.command_seq + 1
        node = socket.assigns.node
        point = socket.assigns.point
        project_root = socket.assigns.project_root

        socket =
          socket
          |> cancel_async(:command)
          |> assign(command_seq: seq, error: nil)
          |> put_flash(:info, gettext("Running '%{command}'…", command: command))

        # `start_async/3` spawns under the LiveView; it cannot fail, so there is
        # no "could not start" arm to clear here.
        {:noreply,
         start_async(socket, :command, fn ->
           {seq, node, point, command,
            SafeCall.run(fn -> Commands.run(cmd_string, project_root) end)}
         end)}
    end
  end

  def handle_event("run_command", _params, socket), do: {:noreply, socket}

  def handle_event("pick_member_directory", params, socket) when is_map(params) do
    picker_id = picker_param(params)
    socket = assign(socket, :picker_error, nil)

    # wx dialogs must only ever pop on the LOCAL node: on a remote/headless
    # node the pick can never work, so report it immediately.
    if socket.assigns.remote or socket.assigns.node != node() do
      {:noreply, push_picker_unavailable(socket, picker_id)}
    else
      module =
        Application.get_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker)

      if Code.ensure_loaded?(module) do
        case start_picker(socket, module, picker_id) do
          {:ok, _pid} ->
            # The dialog runs in the worker; its result arrives through
            # `Phoenix.LiveView.send_update/3` (see `start_picker/3`).
            {:noreply, socket}

          {:error, _reason} ->
            {:noreply, push_picker_unavailable(socket, picker_id)}
        end
      else
        {:noreply, push_picker_unavailable(socket, picker_id)}
      end
    end
  end

  def handle_event("pick_member_directory", _params, socket), do: {:noreply, socket}

  # ---------------------------------------------------------------------------
  # Async continuations
  # ---------------------------------------------------------------------------

  @impl true
  def handle_async(:load, {:ok, {seq, node, point, value}}, socket) do
    if current?(socket, seq, node, point) do
      case value do
        {:ok, {:ok, editor}} ->
          {:noreply,
           socket
           |> assign(:loading, false)
           |> assign(:load_error, nil)
           |> assign(editor)}

        {:ok, {:error, reason}} ->
          {:noreply,
           socket
           |> assign(:loading, false)
           |> assign(:workspace, nil)
           |> assign(:load_error, Workspace.error_message(reason))}

        {:error, _reason} ->
          {:noreply,
           socket
           |> assign(:loading, false)
           |> assign(:workspace, nil)
           |> assign(:load_error, Workspace.error_message(:vct_unavailable))}
      end
    else
      {:noreply, socket}
    end
  end

  # The loading task died before answering (an exit inside the read): clear the
  # flag and surface a retry-able error instead of leaving the editor stuck.
  def handle_async(:load, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:loading, false)
     |> assign(:load_error, Workspace.error_message(:vct_unavailable))}
  end

  def handle_async(:save, {:ok, {save_seq, node, point, action, value}}, socket) do
    if current_save?(socket, save_seq, node, point) do
      socket = assign(socket, :saving, nil)

      case workspace_result(value) do
        {:ok, _entry} ->
          socket =
            socket
            |> after_saved(action)
            |> start_load()

          {:noreply, maybe_notify(socket)}

        {:error, reason} ->
          # Keep the typed drafts (and the pending member text) so a refused
          # value can be corrected and resubmitted.
          {:noreply, put_error(socket, Workspace.error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_async(:save, {:exit, _reason}, socket) do
    # `start_async/3` always answers, but a task killed with its parent sends
    # nothing; this arm exists so the in-flight marker can never stick.
    {:noreply,
     socket
     |> assign(:saving, nil)
     |> put_error(gettext("Could not save the project. Try again."))}
  end

  def handle_async(:command, {:ok, {command_seq, node, point, command, value}}, socket) do
    if current_command?(socket, command_seq, node, point) do
      case value do
        {:ok, {:ok, output, _exit_code}} ->
          {:noreply,
           put_flash(
             socket,
             :info,
             gettext("Command '%{command}' completed:\n%{output}",
               command: command,
               output: Commands.truncate_output(output)
             )
           )}

        {:ok, {:error, message}} ->
          {:noreply,
           put_error(
             socket,
             gettext("Command '%{command}' failed: %{reason}",
               command: command,
               reason: message
             )
           )}

        {:error, _reason} ->
          {:noreply,
           put_error(
             socket,
             gettext("Could not run '%{command}'. Please try again.", command: command)
           )}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_async(:command, {:exit, _reason}, socket) do
    {:noreply, put_error(socket, gettext("Could not run the command. Please try again."))}
  end

  # ---------------------------------------------------------------------------
  # Editor state machine
  # ---------------------------------------------------------------------------

  defp prepared_point(%{"point" => point}) when is_binary(point) and point != "", do: point
  defp prepared_point(_params), do: nil

  # A fresh editor generation: cancel every in-flight answer, clear every draft
  # and the previous error, then load THIS point in ONE async pass.
  defp prepare(socket, point) do
    socket
    |> cancel_async(:load)
    |> cancel_async(:save)
    |> cancel_async(:command)
    |> clear_editor_flash()
    |> assign(
      point: point,
      prepared?: true,
      workspace: nil,
      name_input: nil,
      description_input: nil,
      member_input: "",
      project_root: nil,
      project_config: nil,
      worktree_script: nil,
      commands: %{},
      saving: nil,
      error: nil,
      load_error: nil,
      picker_error: nil,
      picker_unavailable: nil,
      seq: (socket.assigns.seq || 0) + 1
    )
    |> start_load()
  end

  defp start_load(socket) do
    if connected?(socket) do
      seq = socket.assigns.seq
      node = socket.assigns.node
      point = socket.assigns.point

      socket
      |> cancel_async(:load)
      |> assign(:loading, true)
      |> start_async(:load, fn ->
        {seq, node, point, SafeCall.run(fn -> load_editor(node, point) end)}
      end)
    else
      # A DEAD render (the layout suites render `Layouts.app/1` through
      # `render_component/2`): nothing to load and no socket to answer into.
      socket
    end
  end

  # ONE off-process read of the WHOLE editor state: the workspace roster entry
  # plus the primary member's parsed config. `read_project_config/2` failing
  # degrades to "no genesis.toml" (the same answer an empty file gets).
  defp load_editor(node, point) do
    entries = NodeContext.workspace_entries(node)

    case Workspace.entry(entries, point) do
      nil ->
        {:error, :not_found}

      entry ->
        project_root = Workspace.primary_path(entry)
        {config, worktree_script, commands} = primary_config(node, project_root)

        {:ok,
         %{
           workspace: entry,
           project_root: project_root,
           project_config: config,
           worktree_script: worktree_script,
           commands: commands
         }}
    end
  end

  defp primary_config(node, path) when is_binary(path) and path != "" do
    config =
      case NodeContext.read_project_config(node, path) do
        %{} = config -> config
        _nil_or_error -> nil
      end

    Project.load_project_config(node, path, config)
  end

  defp primary_config(_node, _path), do: {nil, nil, %{}}

  # ONE off-process member/details mutation. The monotonic `save_seq` tags the
  # answer, `saving` is the ONE in-flight marker (cleared by every outcome in
  # `handle_async(:save, …)`).
  defp spawn_save(socket, action, fun) do
    save_seq = (socket.assigns.save_seq || 0) + 1
    node = socket.assigns.node
    point = socket.assigns.point

    socket
    |> cancel_async(:save)
    |> assign(save_seq: save_seq, saving: action, error: nil)
    |> start_async(:save, fn ->
      {save_seq, node, point, action, SafeCall.run(fn -> fun.(node) end)}
    end)
  end

  defp after_saved(socket, :add_member), do: assign(socket, :member_input, "")

  defp after_saved(socket, :details),
    do: assign(socket, name_input: nil, description_input: nil)

  defp after_saved(socket, _action), do: socket

  # The parent's reload hook: only a non-nil atom `notify` tag is sent, and it
  # goes to the LiveView process (`self()` in a component IS the LiveView).
  defp maybe_notify(socket) do
    case socket.assigns.notify do
      tag when is_atom(tag) and not is_nil(tag) ->
        send(self(), {tag, socket.assigns.node, socket.assigns.point})
        socket

      _ ->
        socket
    end
  end

  defp current?(socket, seq, node, point) do
    {seq, node, point} == {socket.assigns.seq, socket.assigns.node, socket.assigns.point}
  end

  defp current_save?(socket, seq, node, point) do
    {seq, node, point} ==
      {socket.assigns.save_seq, socket.assigns.node, socket.assigns.point}
  end

  defp current_command?(socket, seq, node, point) do
    {seq, node, point} ==
      {socket.assigns.command_seq, socket.assigns.node, socket.assigns.point}
  end

  # `SafeCall.run/1` wraps the answer it captured, while `WorkspaceEdit.*`
  # already answer `{:ok, entry} | {:error, reason}`: a clean answer is
  # double-wrapped, a caught exit arrives as a bare `{:error, reason}`.
  defp workspace_result({:ok, {:ok, entry}}), do: {:ok, entry}
  defp workspace_result({:ok, {:error, reason}}), do: {:error, reason}
  defp workspace_result({:error, reason}), do: {:error, reason}
  defp workspace_result({:ok, entry}), do: {:ok, entry}

  defp usable_point?(point), do: is_binary(point) and point != ""

  # The component's OWN visible error: `editor/1` renders `@error` at the top of
  # the settings body, so a refusal is readable no matter which host mounts it
  # (the global dialog and the /projects composer render no flash group). The
  # flash put alongside it stays harmless for hosts that DO render one.
  defp put_error(socket, message) do
    socket
    |> assign(:error, message)
    |> put_flash(:error, message)
  end

  defp text_of(value) when is_binary(value), do: value
  defp text_of(_value), do: ""

  # ---------------------------------------------------------------------------
  # Directory picker (member-add "Browse…")
  # ---------------------------------------------------------------------------

  defp picker_param(params) do
    case Map.get(params, "picker_id") || Map.get(params, "picker-id") do
      picker_id when is_binary(picker_id) and picker_id != "" -> picker_id
      _missing -> @picker_id
    end
  end

  defp push_picker_unavailable(socket, picker_id) do
    socket
    |> push_event("picker_result:#{picker_id}", %{unavailable: true})
    |> assign(:picker_error, picker_unavailable_hint())
  end

  defp picker_unavailable_hint do
    gettext("The file picker is unavailable — type the path instead.")
  end

  # The native dialog must NEVER run in the component (or LiveView) process:
  # a supervised worker calls the picker and waits for its reply message, then
  # delivers the answer back with `Phoenix.LiveView.send_update/3` — from a
  # Task `self()` is the Task, so the LiveView pid and the component id are
  # captured HERE, before the spawn.
  defp start_picker(socket, module, picker_id) do
    lv_pid = self()
    component_id = socket.assigns.id

    Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
      case SafeCall.run(fn -> module.pick(self(), picker_id) end) do
        {:ok, :ok} ->
          await_pick(lv_pid, component_id, picker_id)

        _refused_or_failed ->
          send_update(lv_pid, __MODULE__, id: component_id, picker_unavailable: picker_id)
      end
    end)
  end

  defp await_pick(lv_pid, component_id, picker_id) do
    receive do
      {:directory_picker_result, ^picker_id, result} ->
        deliver_pick(lv_pid, component_id, picker_id, result)
    after
      @picker_timeout_ms ->
        # Give up quietly: the user may simply have left the dialog open. The
        # hint below is what the manual-entry fallback needs.
        send_update(lv_pid, __MODULE__,
          id: component_id,
          picker_error: picker_unavailable_hint()
        )
    end
  end

  defp deliver_pick(lv_pid, component_id, _picker_id, {:ok, path}) when is_binary(path) do
    # Fill the member input only — the user still submits the add form.
    send_update(lv_pid, __MODULE__, id: component_id, member_input: path)
  end

  defp deliver_pick(_lv_pid, _component_id, _picker_id, :cancelled), do: :ok

  defp deliver_pick(lv_pid, component_id, picker_id, _unavailable_or_error) do
    send_update(lv_pid, __MODULE__, id: component_id, picker_unavailable: picker_id)
  end

  # A component socket only carries a `:flash` assign once something put one
  # there, so the clear is guarded (prepare/2 resets the editor per point).
  defp clear_editor_flash(socket) do
    if Map.has_key?(socket.assigns, :flash),
      do: Phoenix.LiveView.clear_flash(socket),
      else: socket
  end
end
