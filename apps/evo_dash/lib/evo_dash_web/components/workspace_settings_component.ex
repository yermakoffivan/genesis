defmodule EvoDashWeb.WorkspaceSettingsComponent do
  @moduledoc """
  The editor on the dedicated Workspace Settings page (`id="project-settings-editor"`).

  The parent supplies the workspace point and node context via assigns. The
  component owns the drafts, member roster, primary repository facts, and
  directory picker. Loads, saves, commands and picks run off-process; their
  replies cannot update a different editor scope.

  With `notify={tag}`, a successful mutation sends `{tag, node, point}` to
  the hosting LiveView so it can refresh its project navigation. A save that
  MOVES the workspace's point (a slug change) answers
  `{{tag, :slug_changed}, node, new_point}` instead — this component never
  builds router URLs, so the host owns the navigation to the new point.
  """
  use EvoDashWeb, :live_component

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.ProjectsLive.Commands
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoDashWeb.ProjectsLive.WorkspaceEdit

  @parent_assigns [
    :id,
    :dialog?,
    :node,
    :node_id,
    :point,
    :notify,
    :platform,
    :tauri_detected,
    :remote
  ]
  @async_operations [:load, :save, :command]
  @picker_id "workspace_member"
  # The native dialog may legitimately stay open for minutes.
  @picker_timeout_ms 300_000

  @editor_facts %{
    workspace: nil,
    project_root: nil,
    project_config: nil,
    worktree_script: nil,
    commands: %{}
  }
  @editor_state Map.merge(@editor_facts, %{
                  name_input: nil,
                  slug_input: nil,
                  description_input: nil,
                  member_input: "",
                  saving: nil,
                  loading: false,
                  error: nil,
                  load_error: nil,
                  picker_error: nil,
                  picker_request: nil
                })

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(@editor_state)
     |> assign(
       node: node(),
       node_id: nil,
       point: nil,
       dialog?: false,
       notify: nil,
       platform: platform(),
       tauri_detected: EvoDash.UpdateStatus.desktop?(),
       remote: nil,
       remote?: false,
       scope: nil,
       generation: nil
     )}
  end

  @impl true
  def update(%{picker_result: {request, picker_id, result}}, socket) when is_reference(request) do
    # A worker's partial update is not a parent render. A unique request also
    # protects a newly mounted editor with the same component id.
    if request == socket.assigns.picker_request do
      socket = assign(socket, :picker_request, nil)
      {:ok, apply_pick(socket, picker_id, result)}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket = assign(socket, Map.take(assigns, @parent_assigns))
    %{node: node, node_id: node_id, point: point, remote: remote} = socket.assigns
    remote? = remote == true or not is_nil(node_id) or (not is_nil(node) and node != node())
    target = usable_node(node, remote?)
    scope = {node, node_id, point, target}
    socket = assign(socket, :remote?, remote?)

    if scope == socket.assigns.scope do
      {:ok, socket}
    else
      {:ok, reset_scope(socket, scope)}
    end
  end

  # NodeAware uses the local BEAM node as a placeholder for a remote target
  # that has not connected yet. Neither that placeholder nor nil is readable.
  defp usable_node(node, remote?) when is_atom(node) and node not in [nil, false, true, :""] do
    if remote? and node == node(), do: nil, else: node
  end

  defp usable_node(_node, _remote?), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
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
      <p role="status" class="text-sm text-base-content/70">
        <%= cond do %>
          <% @loading -> %>
            {gettext("Loading workspace…")}
          <% is_nil(@workspace) and is_nil(@load_error) -> %>
            {gettext("Select a workspace first.")}
          <% true -> %>
        <% end %>
      </p>
      <p
        :if={@picker_error}
        id="workspace-settings-picker-hint"
        role="status"
        class="text-xs text-warning mb-2"
      >
        {@picker_error}
      </p>
      <fieldset
        :if={@workspace}
        disabled={@loading or @saving != nil}
        aria-busy={@loading}
        class="min-w-0"
      >
        <EvoDashWeb.ProjectComponents.project_settings_body
          target={@myself}
          workspace={@workspace}
          workspace_name_input={@name_input}
          workspace_slug_input={@slug_input}
          workspace_description_input={@description_input}
          workspace_member_input={@member_input}
          workspace_saving={@saving}
          project_root={@project_root}
          project_config={@project_config}
          worktree_script={@worktree_script}
          commands={@commands}
          tauri_detected={@tauri_detected}
          platform={@platform}
          remote={@remote?}
          active_project={@point}
        />
      </fieldset>
    </div>
    """
  end

  defguardp editable?(assigns)
            when not is_nil(assigns.workspace) and not assigns.loading and is_nil(assigns.saving)

  @impl true
  def handle_event("dismiss_workspace_error", _params, socket) do
    {:noreply, assign(socket, :error, nil)}
  end

  def handle_event("workspace_details_input", %{"name" => name} = params, socket)
      when editable?(socket.assigns) and is_binary(name) do
    # The slug key is captured only when the form carries it (a partial change
    # payload tolerates its absence and keeps the stored slug).
    {:noreply,
     assign(socket,
       name_input: name,
       slug_input: Map.get(params, "slug"),
       description_input: Map.get(params, "description")
     )}
  end

  def handle_event("save_workspace_details", _params, socket) when editable?(socket.assigns) do
    %{
      point: point,
      workspace: entry,
      name_input: name,
      description_input: description,
      slug_input: slug_input
    } = socket.assigns

    current = Workspace.display_name(entry, point)
    current_slug = Workspace.slug(entry)
    name = name || current
    description = description || text_of(Map.get(entry, :description))
    # An untouched slug draft keeps the workspace's current slug.
    slug = slug_input || current_slug

    # The slug rules apply to a CHANGE only: an untouched draft is spawned
    # without pre-validation, so a legacy spaced slug stays editable.
    if slug_changed?(slug, current_slug) and not Workspace.valid_slug?(slug) do
      # Never spawn a save the core would refuse: report the localized slug
      # rule immediately and keep every draft.
      {:noreply, put_error(socket, Workspace.error_message(:invalid_slug))}
    else
      {:noreply,
       spawn_save(socket, :details, fn node ->
         WorkspaceEdit.save_details_with_slug(node, point, name, description, current, slug)
       end)}
    end
  end

  def handle_event("workspace_member_input", %{"member" => value}, socket)
      when editable?(socket.assigns) and is_binary(value) do
    {:noreply, assign(socket, :member_input, value)}
  end

  def handle_event("add_workspace_member", _params, socket) when editable?(socket.assigns) do
    %{point: point, member_input: value} = socket.assigns
    {:noreply, spawn_save(socket, :add_member, &WorkspaceEdit.add_member(&1, point, value))}
  end

  def handle_event("remove_workspace_member", %{"member-id" => member_id}, socket)
      when editable?(socket.assigns) and is_binary(member_id) and member_id != "" do
    point = socket.assigns.point

    {:noreply,
     spawn_save(socket, :remove_member, &WorkspaceEdit.remove_member(&1, point, member_id))}
  end

  def handle_event(
        "move_workspace_member",
        %{"member-id" => member_id, "direction" => direction},
        socket
      )
      when editable?(socket.assigns) and is_binary(member_id) and member_id != "" and
             direction in ["up", "down"] do
    %{point: point, workspace: entry} = socket.assigns
    ids = Workspace.ordered_member_ids(entry)

    {:noreply,
     spawn_save(
       socket,
       :reorder,
       &WorkspaceEdit.move_member(&1, point, member_id, direction, ids)
     )}
  end

  def handle_event("run_command", %{"command" => command}, socket)
      when editable?(socket.assigns) and is_binary(command) do
    case Commands.lookup(socket.assigns.commands, command) do
      nil ->
        {:noreply, put_error(socket, gettext("Command not found: %{command}", command: command))}

      cmd_string ->
        root = socket.assigns.project_root

        {:noreply,
         socket
         |> assign(:error, nil)
         |> put_flash(:info, gettext("Running '%{command}'…", command: command))
         |> start_editor_async(:command, fn ->
           {command, SafeCall.run(fn -> Commands.run(cmd_string, root) end)}
         end)}
    end
  end

  def handle_event("pick_member_directory", params, socket)
      when editable?(socket.assigns) and is_map(params) and is_nil(socket.assigns.picker_request) do
    picker_id = picker_param(params)
    socket = assign(socket, :picker_error, nil)
    module = Application.get_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker)

    # The native dialog belongs to this machine, not a remote repository host.
    if not socket.assigns.remote? and Code.ensure_loaded?(module) do
      request = make_ref()

      case start_picker(socket, module, picker_id, request) do
        {:ok, _pid} -> {:noreply, assign(socket, :picker_request, request)}
        {:error, _reason} -> {:noreply, push_picker_unavailable(socket, picker_id)}
      end
    else
      {:noreply, push_picker_unavailable(socket, picker_id)}
    end
  end

  # Ignore malformed input and events sent while this editor is not ready.
  def handle_event(event, _params, socket)
      when event in ~w(workspace_details_input save_workspace_details workspace_member_input
                       add_workspace_member remove_workspace_member move_workspace_member
                       run_command pick_member_directory),
      do: {:noreply, socket}

  @impl true
  def handle_async(
        {operation, generation},
        result,
        %{assigns: %{generation: generation}} = socket
      ) do
    {:noreply, finish_async(operation, result, socket)}
  end

  def handle_async({_operation, _stale_generation}, _result, socket), do: {:noreply, socket}

  defp finish_async(:load, {:ok, {:ok, {:ok, editor}}}, socket) do
    socket
    |> assign(loading: false, load_error: nil)
    |> assign(editor)
  end

  defp finish_async(:load, {:ok, {:ok, {:error, reason}}}, socket),
    do: load_failed(socket, reason)

  defp finish_async(:load, _failure, socket), do: load_failed(socket, :vct_unavailable)

  defp finish_async(:save, {:ok, {action, {:ok, {:ok, entry}}}}, socket) do
    point = socket.assigns.point

    case entry do
      # A slug change MOVES the point: the page navigates to the new one and
      # remounts this editor, so no reload here (the old point no longer exists).
      # The success flash is set by the HOST, on the page the user lands on.
      %{point: new_point} when action == :details and new_point != point ->
        socket
        |> assign(:saving, nil)
        |> after_saved(:details)
        |> notify_slug_changed(new_point)

      _entry ->
        socket
        |> assign(:saving, nil)
        |> after_saved(action)
        |> start_load()
        |> maybe_notify()
    end
  end

  defp finish_async(:save, {:ok, {_action, {:ok, {:error, reason}}}}, socket) do
    # Keep the drafts and member text so the user can correct and resubmit.
    socket |> assign(:saving, nil) |> put_error(Workspace.error_message(reason))
  end

  defp finish_async(:save, _failure, socket) do
    socket
    |> assign(:saving, nil)
    |> put_error(gettext("Could not save the workspace. Try again."))
  end

  defp finish_async(:command, {:ok, {command, {:ok, {:ok, output, _exit_code}}}}, socket) do
    put_flash(
      socket,
      :info,
      gettext("Command '%{command}' completed:\n%{output}",
        command: command,
        output: Commands.truncate_output(output)
      )
    )
  end

  defp finish_async(:command, {:ok, {command, {:ok, {:error, message}}}}, socket) do
    put_error(
      socket,
      gettext("Command '%{command}' failed: %{reason}", command: command, reason: message)
    )
  end

  defp finish_async(:command, {:ok, {command, {:error, _reason}}}, socket) do
    put_error(socket, gettext("Could not run '%{command}'. Please try again.", command: command))
  end

  defp finish_async(:command, {:exit, _reason}, socket) do
    put_error(socket, gettext("Could not run the command. Please try again."))
  end

  # The generation is part of the task NAME, so even a task exit is scoped.
  # Within one scope LiveView drops superseded replies for the same name.
  defp start_editor_async(socket, operation, fun) do
    name = {operation, socket.assigns.generation}
    socket |> cancel_async(name) |> start_async(name, fun)
  end

  defp reset_scope(socket, {_node, _node_id, point, target} = scope) do
    generation = socket.assigns.generation

    socket =
      Enum.reduce(@async_operations, socket, fn operation, acc ->
        cancel_async(acc, {operation, generation})
      end)
      |> clear_editor_flash()
      |> assign(@editor_state)
      |> assign(scope: scope, generation: make_ref())

    cond do
      not usable_point?(point) -> socket
      is_nil(target) -> assign(socket, :load_error, gettext("The selected node is unavailable."))
      true -> start_load(socket)
    end
  end

  defp usable_point?(point), do: is_binary(point) and String.trim(point) != ""

  defp start_load(socket) do
    {_node, _node_id, point, target} = socket.assigns.scope
    socket = assign(socket, loading: true, load_error: nil)

    if connected?(socket) do
      start_editor_async(socket, :load, fn ->
        SafeCall.run(fn -> load_editor(target, point) end)
      end)
    else
      # The disconnected render announces loading but never touches the store.
      socket
    end
  end

  defp load_failed(socket, reason) do
    socket
    |> assign(@editor_facts)
    |> assign(loading: false, load_error: Workspace.error_message(reason))
  end

  defp load_editor(node, point) do
    # Lookup distinguishes a missing workspace from a failed registry/RPC read.
    # The exact match rules out a repository point resolving to its owner.
    case NodeContext.workspace_for_path(node, point) do
      {:ok, %{point: ^point} = entry} ->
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

      {:ok, _other_entry} ->
        {:error, :not_found}

      {:error, :not_found} = error ->
        error

      {:error, _reason} ->
        {:error, :vct_unavailable}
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

  defp spawn_save(socket, action, fun) do
    {_node, _node_id, _point, target} = socket.assigns.scope

    socket
    |> assign(saving: action, error: nil)
    |> start_editor_async(:save, fn -> {action, SafeCall.run(fn -> fun.(target) end)} end)
  end

  defp after_saved(socket, :add_member), do: assign(socket, :member_input, "")

  defp after_saved(socket, :details),
    do: assign(socket, name_input: nil, slug_input: nil, description_input: nil)

  defp after_saved(socket, _action), do: socket

  defp maybe_notify(socket) do
    case socket.assigns.notify do
      tag when is_atom(tag) and not is_nil(tag) ->
        send(self(), {tag, socket.assigns.node, socket.assigns.point})
        socket

      _ ->
        socket
    end
  end

  # The host owns navigation: tell it the point MOVED so it can route to the
  # new one (this component never builds a router URL itself).
  defp notify_slug_changed(socket, new_point) do
    case socket.assigns.notify do
      tag when is_atom(tag) and not is_nil(tag) ->
        send(self(), {{tag, :slug_changed}, socket.assigns.node, new_point})
        socket

      _ ->
        socket
    end
  end

  defp put_error(socket, message) do
    socket |> assign(:error, message) |> put_flash(:error, message)
  end

  defp clear_editor_flash(socket) do
    if Map.has_key?(socket.assigns, :flash),
      do: Phoenix.LiveView.clear_flash(socket),
      else: socket
  end

  defp text_of(value) when is_binary(value), do: value
  defp text_of(_value), do: ""

  # True only when `slug` asks for a DIFFERENT slug than `current`: a blank or
  # trimmed-equal draft is untouched and never validated.
  defp slug_changed?(slug, current) when is_binary(slug) do
    case String.trim(slug) do
      "" -> false
      trimmed -> trimmed != current
    end
  end

  defp slug_changed?(_slug, _current), do: false

  defp platform do
    case :os.type() do
      {:win32, _} -> "windows"
      {:unix, :darwin} -> "macos"
      _ -> "linux"
    end
  end

  defp picker_param(params) do
    case Map.get(params, "picker_id") || Map.get(params, "picker-id") do
      picker_id when is_binary(picker_id) and picker_id != "" -> picker_id
      _missing -> @picker_id
    end
  end

  defp push_picker_unavailable(socket, picker_id) do
    socket
    |> push_event("picker_result:#{picker_id}", %{unavailable: true})
    |> assign(:picker_error, gettext("The file picker is unavailable — type the path instead."))
  end

  defp apply_pick(socket, _picker_id, {:ok, path}) when is_binary(path) do
    # Only fill the input; adding the repository still requires a form submit.
    assign(socket, :member_input, path)
  end

  defp apply_pick(socket, _picker_id, :cancelled), do: socket

  defp apply_pick(socket, picker_id, _unavailable_or_error),
    do: push_picker_unavailable(socket, picker_id)

  defp start_picker(socket, module, picker_id, request) do
    lv_pid = self()
    component_id = socket.assigns.id

    Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
      result =
        case SafeCall.run(fn -> module.pick(self(), picker_id) end) do
          {:ok, :ok} -> await_pick(picker_id)
          _refused_or_failed -> :unavailable
        end

      send_update(lv_pid, __MODULE__,
        id: component_id,
        picker_result: {request, picker_id, result}
      )
    end)
  end

  defp await_pick(picker_id) do
    receive do
      {:directory_picker_result, ^picker_id, result} -> result
    after
      @picker_timeout_ms -> :unavailable
    end
  end
end
