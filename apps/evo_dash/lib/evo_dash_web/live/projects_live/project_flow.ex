defmodule EvoDashWeb.ProjectsLive.ProjectFlow do
  @moduledoc """
  Project opening/creation flows for the dashboard.

  Under the phase-2 model (`docs/workspace-model.md`) a PROJECT **IS** a
  workspace: the page's selection value is the workspace point
  (`vct:///workspaces/<slug>`). Opening a repository path means resolving (or
  creating) the workspace that owns it, which is an RPC/filesystem round trip —
  so every open goes through `request_open/3`, which runs
  `EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open/2` OFF the LiveView
  process inside `EvoDash.SafeCall` and reports back as
  `{:workspace_opened, seq, node, value}` (the `SafeCall` tag travels NESTED,
  so the message is `{{:workspace_opened, seq, node, value}, result}`). While it
  is in flight `:remote_project_loading` holds the requested value.

  `activate/2` is the SYNCHRONOUS half used by `handle_params/3`: it assigns the
  selection from the ALREADY-LOADED workspace roster — no RPC, no filesystem
  read — and only re-reads the local primary member's `genesis.toml` when one
  exists.

  All paths are node-aware: a remote context (`socket.assigns[:current_node_id]
  != nil`) keeps `@current_node` as the target node and the resolution runs on
  that node's filesystem/store through `EvoDash.NodeContext`.
  """

  use Gettext, backend: EvoDashWeb.Gettext
  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, push_patch: 2]
  import EvoDashWeb.Helpers, only: [mode_info_message: 1]

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.ModelSelectionScope
  alias EvoDashWeb.ProjectsLive.Overview
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.TaskSubmit
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoDashWeb.ProjectsLive.WorkspaceEdit
  alias EvoDashWeb.RemoteGateComponents
  alias EvoDashWeb.WorkbenchComponent

  # The ONE-SHOT marker telling the next `activate/2` that the selection came
  # from `create_project/2` (the palette's "Create New Project" action) rather
  # than from OPENING an existing project. It has to survive the round trip
  # `create_project/2` → `request_open/3` (off-process resolution) →
  # `{{:workspace_opened, …}, result}` → `activate_selection/2`: all of those
  # run in this same LiveView process, so a plain assign carries it across the
  # `push_patch`. `activate/2` consumes and clears it, and every plain open
  # clears it too, so a later activation can never inherit it.
  @create_intent :project_create_intent

  # ───────────────────────────────────────────────────────────────────────────
  # Path normalization
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Normalizes a user-supplied project path for server-side use.

  Returns `{:ok, expanded}` when the trimmed input is genuinely
  tilde-expandable (`~`, `~/...`, and — on Windows only — `~\\...`) or an
  absolute path (Unix `/foo`, Windows `C:\\foo`/`D:/bar`), with
  `Path.expand/1` applied to the result.

  UNC paths (`//wsl.localhost/...`, `\\\\server\\share\\...`) are normalized
  WITHOUT `Path.expand/1`: `Path.expand` preserves a `//`-prefixed UNC root
  only on Windows — on any other OS it collapses the `//` to `/` (POSIX) or
  cwd-joins the `\\\\`-prefixed path, corrupting the path. They are instead
  converted to forward-slash form with trailing separators stripped (via
  `EvoGit.Platform.normalize_separators/1` and
  `EvoGit.Platform.trim_trailing_separators/1`) and passed through intact.

  Returns `{:error, :blank}` for empty/whitespace input and
  `{:error, :relative}` for anything else: bare names, volume-relative
  (`D:Test`), root-relative (`\\Test`), `~foo`, and `~\\x` off Windows.

  Relative input is REJECTED rather than `Path.expand`-joined against the BEAM
  VM's cwd — on the Windows desktop app that cwd is the Tauri process's
  inherited cwd (typically the install dir), so a cwd-join would silently
  create/register projects in the wrong location.
  """
  @spec normalize_project_path(String.t()) ::
          {:ok, String.t()} | {:error, :blank} | {:error, :relative}
  def normalize_project_path(input) do
    trimmed = String.trim(input)

    cond do
      trimmed == "" ->
        {:error, :blank}

      expandable_tilde?(trimmed) ->
        # Tilde expansion is cwd-independent — safe to expand on any platform.
        {:ok, Path.expand(trimmed)}

      String.starts_with?(trimmed, "//") or String.starts_with?(trimmed, "\\\\") ->
        # UNC path (`//wsl.localhost/...`, `\\server\share\...`) — NEVER
        # Path.expand against a non-matching OS: `Path.expand` collapses a
        # `//`-prefixed root to `/` on POSIX and cwd-joins a `\\`-prefixed
        # path. Normalize separators to forward slashes + strip trailing
        # separators instead, so the path round-trips intact.
        {:ok,
         trimmed
         |> EvoGit.Platform.normalize_separators()
         |> EvoGit.Platform.trim_trailing_separators()}

      EvoGit.Platform.absolute_path?(trimmed) ->
        {:ok, Path.expand(trimmed)}

      true ->
        {:error, :relative}
    end
  end

  @doc """
  Normalizes a user-supplied project path for use on a REMOTE node.

  The local `normalize_project_path/1` must NOT be applied to remote paths:
  its `Path.expand/1` step runs against the DASHBOARD's OS, not the remote
  node's. A Windows dashboard classifies a POSIX absolute path
  (`/home/user/repo` — `Path.type/1` → `:volumerelative`) as relative, and
  `Path.expand("/home/...")` would rewrite it to a drive-letter path; a POSIX
  dashboard would cwd-join a Windows remote path (`C:\\work\\repo`). This
  function therefore performs NO local `Path.expand` on absolute input:

  - blank → `{:error, :blank}`
  - absolute (POSIX leading `/` — incl. `//`-prefixed forward-slash UNC — or
    Windows-style drive letter/backslash UNC, via the node-agnostic
    `remote_absolute_path?/1` predicate) → `{:ok, trimmed}` passed through
    VERBATIM — no `Path.expand`, no separator normalization (the remote
    node's own OS understands its separators)
  - genuinely tilde-expandable (`~`, `~/...`, `~\\...` — same
    `expandable_tilde?/1` predicate as the local path) → expanded on the
    REMOTE node via the node-aware RPC so the remote user's home is used, not
    the dashboard user's. The expander is injectable via the
    `:remote_path_expand_runner` seam (test seam, chain-scoped through
    `EvoDash.Seam.get/2`, same pattern as `:merge_check_runner`); RPC failure
    or a non-binary result falls back to the raw input
  - anything else → `{:error, :relative}`
  """
  @spec normalize_remote_project_path(node(), String.t()) ::
          {:ok, String.t()} | {:error, :blank} | {:error, :relative}
  def normalize_remote_project_path(node, input) do
    trimmed = String.trim(input)

    cond do
      trimmed == "" ->
        {:error, :blank}

      expandable_tilde?(trimmed) ->
        # Tilde expansion is cwd-independent but HOME-dependent: expand on the
        # remote node so the remote user's home resolves correctly. The runner
        # is resolved at CALL time through the chain-scoped `EvoDash.Seam.get/2`
        # so tests can inject a fake without a connected node and without
        # reaching another test's page; any failure degrades to the raw input.
        expand_runner =
          EvoDash.Seam.get(:remote_path_expand_runner) || (&default_remote_path_expand/2)

        case expand_runner.(node, trimmed) do
          {:ok, expanded} when is_binary(expanded) -> {:ok, expanded}
          _ -> {:ok, trimmed}
        end

      remote_absolute_path?(trimmed) ->
        # Absolute (POSIX or Windows-style, incl. UNC) — pass through verbatim.
        # NO local Path.expand and NO separator normalization: the remote
        # node's own OS understands its separators, and a dashboard on a
        # different OS would rewrite the path.
        {:ok, trimmed}

      true ->
        {:error, :relative}
    end
  end

  # Default tilde expander for remote paths: runs `Path.expand/1` on the
  # REMOTE node via the node-aware RPC chain so the remote user's home is
  # used. `NodeContext.call_remote/4` returns `{:ok, term} | {:error, term}` —
  # a non-binary result or any failure (e.g. node down) falls back to the raw
  # input, which the caller then uses as-is.
  defp default_remote_path_expand(node, path) do
    case NodeContext.call_remote(node, Path, :expand, [path]) do
      {:ok, expanded} when is_binary(expanded) -> {:ok, expanded}
      _ -> {:ok, path}
    end
  end

  # Only `~`, `~/...`, and (on Windows) `~\\...` are expanded by Path.expand/1
  # without cwd-joining. `~foo` NEVER expands on any platform, and `~\\x` does
  # not expand off Windows — both would be cwd-joined, so they must fall
  # through to the relative branch above.
  defp expandable_tilde?(trimmed) do
    trimmed == "~" or
      String.starts_with?(trimmed, "~/") or
      (EvoGit.Platform.windows?() and String.starts_with?(trimmed, "~\\"))
  end

  @doc """
  Returns true when `path` is an absolute path for the given node.

  On the LOCAL node the existing local-semantics check
  (`EvoGit.Platform.absolute_path?/1`) is used unchanged. On a REMOTE node the
  node-agnostic `remote_absolute_path?/1` predicate is used: a path is
  accepted when it is POSIX-absolute (leading `/`, incl. `//`-prefixed
  forward-slash UNC) OR Windows-style absolute (drive letter / backslash UNC,
  via `EvoGit.Platform.absolute_path?/1`) — the remote node's paths must not
  be judged by the dashboard's host OS: on a Windows dashboard
  `Path.type("/home/user/repo")` is `:volumerelative`, which would wrongly
  drop remote POSIX project links from the palette (and a POSIX dashboard
  would drop remote Windows links). Non-binary paths are always false.
  """
  @spec absolute_path_for_node?(node(), term()) :: boolean()
  def absolute_path_for_node?(node, path) when is_binary(path) do
    if node == node() do
      EvoGit.Platform.absolute_path?(path)
    else
      remote_absolute_path?(path)
    end
  end

  def absolute_path_for_node?(_node, _path), do: false

  # Node-agnostic absolute-path check — never judged by the dashboard's host
  # OS. Accepts POSIX-absolute (leading `/`, which also covers `//`-prefixed
  # forward-slash UNC like `//wsl.localhost/...` on any dashboard OS) OR
  # anything `EvoGit.Platform.absolute_path?/1` accepts (drive letters +
  # backslash UNC — the core predicate is host-OS independent).
  defp remote_absolute_path?(path) when is_binary(path) do
    String.starts_with?(path, "/") or EvoGit.Platform.absolute_path?(path)
  end

  # The one pure, in-memory lookup behind a selection: the workspace point that
  # owns `path` — a member repository path of one of the loaded workspace
  # entries (a workspace is the project unit), or a loaded PROJECT link whose
  # path matches (a legacy project-shaped row). nil when nothing covers it. No
  # store/RPC call.
  @spec link_point_for([map()], term()) :: String.t() | nil
  def link_point_for(entries, path) when is_list(entries) and is_binary(path) do
    Enum.find_value(entries, fn
      %{path: ^path, point: point} when is_binary(point) ->
        point

      %{} = entry ->
        case Map.get(entry, :point) do
          point when is_binary(point) ->
            if member_path?(entry, path), do: point, else: nil

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  def link_point_for(_entries, _path), do: nil

  defp member_path?(entry, path) do
    entry
    |> Map.get(:members)
    |> List.wrap()
    |> Enum.any?(fn
      %{} = member -> Map.get(member, :path) == path
      _ -> false
    end)
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Project creation
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Creates (or reuses) a project from a single full path submitted by the
  create-new-project palette form, then opens it.

  The parent directory need not exist — `File.mkdir_p/1` creates the whole
  chain. LOCAL-only: the palette hides "Create New Project" in remote contexts.

  Creating a project is the ONLY activation that KEEPS the genesis task mode
  the page starts in: the user asked for a new codebase, so the intent is
  marked (`@create_intent`) before the open is requested and consumed by
  `activate/2` once the workspace resolves. A create that does NOT reach an
  in-flight open (a refused path here, or any gated/refused `request_open/3`
  outcome) drops the intent again — it is one-shot per create attempt, never a
  page-level flag a later plain open could inherit.
  """
  @spec create_project(Phoenix.LiveView.Socket.t(), %{optional(String.t()) => term()}) ::
          Phoenix.LiveView.Socket.t()
  def create_project(socket, %{"path" => path}) do
    case create_local_directory(path) do
      {:ok, expanded} ->
        socket
        |> assign(@create_intent, true)
        |> put_flash(:info, gettext("Project created: %{path}", path: expanded))
        |> request_open(
          expanded,
          gettext("Directory does not exist: %{path}", path: expanded)
        )

      {:error, message} ->
        socket
        |> clear_create_intent()
        |> put_flash(:error, message)
    end
  end

  @doc false
  @spec create_local_directory(term()) :: {:ok, String.t()} | {:error, String.t()}
  def create_local_directory(path) do
    with {:ok, expanded} <- normalize_project_path(path),
         {:ok, _name} <- Project.validate_project_name(Path.basename(expanded)) do
      case File.mkdir_p(expanded) do
        :ok ->
          {:ok, expanded}

        {:error, reason} ->
          {:error,
           gettext("Could not create directory: %{path} (%{reason})",
             path: expanded,
             reason: inspect(reason)
           )}
      end
    else
      {:error, :relative} ->
        {:error,
         gettext("Enter a full path, e.g. D:\\Projects\\myproject or /home/user/myproject")}

      {:error, _} ->
        {:error, gettext("Invalid project name")}
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Opening / selection
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Opens a workspace point as the page's selection (the palette row click).

  Only a point already present in the LOADED `:projects` roster is accepted, so
  a crafted payload can never navigate anywhere; the palette closes and the
  `push_patch` makes the point the `?project=` value, which `activate/2` turns
  into the active selection on the resulting `handle_params/3`.

  This is a plain OPEN of an existing project, so any create intent left over
  from an earlier palette action is dropped here — `activate/2` must settle a
  leftover genesis mode on this selection, never keep it.
  """
  @spec open_workspace(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def open_workspace(socket, point) when is_binary(point) do
    socket = clear_create_intent(socket)

    known? =
      Enum.any?(socket.assigns[:projects] || [], fn
        %{} = entry -> Map.get(entry, :point) == point
        _ -> false
      end)

    with true <- open_available?(socket.assigns) and known?,
         to when is_binary(to) <- selection_url(socket.assigns, point) do
      socket
      |> clear_pending_open()
      |> close_palette()
      |> push_patch(to: to)
    else
      _ -> socket
    end
  end

  def open_workspace(socket, _point), do: socket

  @doc """
  Starts resolving `value` to its workspace OFF-PROCESS.

  Rejects a blank/non-binary value by flashing `missing_message`; a value
  already in flight for the current route and selection is a no-op; otherwise
  it becomes `:workspace_open_requested` / `:remote_project_loading` and a
  supervised `EvoDash.SafeCall` child answers
  `{{:workspace_opened, seq, node, value}, result}`. The palette closes
  immediately while the current selection stays until the result lands.

  CONNECTION GATE: the same gate the page's `maybe_request_open/2` applies
  lives here too, because this function is reached by every open/select flow
  (the palette's "Open by path", `create_project/2`, `open_project/2`,
  `select_project/2`). When the page is not connected (the disconnected static
  render) or the viewed target is still connecting / gated
  (`ModelSelectionScope.pending_remote?/1`,
  `RemoteGateComponents.gate_active?/1`) the socket is returned UNCHANGED — no
  spawn, no `:workspace_open_requested` / `:remote_project_loading` and no seq
  bump — so a workspace can never be resolved or linked against the wrong node
  while a remote target is mid-connect.

  Any outcome that does NOT start a resolution (a blank value, a refused value,
  a gated/refused request or a `SafeCall.start/4` that could not spawn) also
  drops the one-shot `@create_intent`: only an open that is actually in flight
  can reach `activate/2` and consume it, so a gated create must not leave the
  intent behind for a later plain open to inherit (that would keep genesis and
  mis-settle the task mode).
  """
  @spec request_open(Phoenix.LiveView.Socket.t(), term(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def request_open(socket, value, missing_message) when is_binary(value) do
    trimmed = String.trim(value)
    scope = open_scope(socket.assigns)

    cond do
      trimmed == "" ->
        socket
        |> clear_create_intent()
        |> put_flash(:error, missing_message)

      # Connection gate (see the @doc above): a disconnected render or a
      # connecting/gated target must not spawn a resolution at all.
      not connected?(socket) ->
        clear_create_intent(socket)

      not open_available?(socket.assigns) ->
        clear_create_intent(socket)

      socket.assigns[:workspace_open_requested] == trimmed and
          socket.assigns[:workspace_open_scope] == scope ->
        socket

      true ->
        seq = (Map.get(socket.assigns, :workspace_open_seq) || 0) + 1
        node = socket.assigns[:current_node]

        case SafeCall.start(
               self(),
               {:workspace_opened, seq, node, trimmed},
               fn -> WorkspaceEdit.resolve_open(node, trimmed) end,
               supervisor: EvoDash.TaskSupervisor
             ) do
          {:ok, _pid} ->
            socket
            |> assign(:workspace_open_requested, trimmed)
            |> assign(:workspace_open_scope, scope)
            |> assign(:workspace_open_seq, seq)
            |> assign(:remote_project_loading, trimmed)
            |> close_palette()

          # `SafeCall.start/4` sends nothing when the child cannot start, so the
          # loading marker must not be set — otherwise it would stick forever.
          # Nothing is in flight, so the create intent cannot be consumed by a
          # later activation and is dropped here.
          {:error, _reason} ->
            socket
            |> clear_create_intent()
            |> put_flash(:error, missing_message)
        end
    end
  end

  def request_open(socket, _value, missing_message) do
    socket
    |> clear_create_intent()
    |> put_flash(:error, missing_message)
  end

  @doc """
  Retires an in-flight open when navigation or the connection gate invalidates
  its scope. Call after assigning the new route and reconnect params, before
  activating the URL selection; leaving and returning cannot revive an old open.
  """
  def discard_stale_open(socket) do
    assigns = socket.assigns

    if assigns[:workspace_open_scope] &&
         (is_nil(assigns[:workspace_open_requested]) or
            assigns.workspace_open_scope != open_scope(assigns) or
            not open_available?(assigns)) do
      socket |> clear_pending_open() |> clear_create_intent()
    else
      socket
    end
  end

  @doc false
  def clear_pending_open(socket) do
    assign(socket,
      workspace_open_requested: nil,
      workspace_open_scope: nil,
      remote_project_loading: nil
    )
  end

  defp open_scope(assigns) do
    reconnect = assigns[:workbench_reconnect_params] || %{}

    {ModelSelectionScope.current(assigns), assigns[:live_action], assigns[:current_path],
     reconnect["project"], reconnect["wb_home"], assigns[:active_project_path]}
  end

  defp open_available?(assigns) do
    not ModelSelectionScope.pending_remote?(assigns) and
      not RemoteGateComponents.gate_active?(assigns)
  end

  @doc """
  The URL for an explicit project selection, preserving the settings surface.
  """
  def selection_url(%{live_action: :settings} = assigns, point) do
    assigns
    |> Map.merge(%{active_project: %{point: point}, active_project_path: point})
    |> Overview.settings_path()
  end

  def selection_url(assigns, point), do: overview_url(assigns[:current_node_id], point)

  @doc """
  The palette "Open by path" action: a workspace point opens directly, every
  other value resolves to the workspace that owns it.

  A plain open of an EXISTING project, so a leftover create intent is dropped
  (`activate/2` then settles a leftover genesis mode).
  """
  @spec open_project(Phoenix.LiveView.Socket.t(), %{optional(String.t()) => term()}) ::
          Phoenix.LiveView.Socket.t()
  def open_project(socket, %{"path" => value}) do
    socket = clear_create_intent(socket)

    if DraftScope.workspace_point?(value) do
      open_workspace(socket, value)
    else
      request_open(
        socket,
        value,
        gettext("Directory does not exist: %{path}. Create a new project instead?", path: value)
      )
    end
  end

  @doc """
  Selecting a project (a row click or a path entry) — same flow as
  `open_project/2` with the selection wording.
  """
  @spec select_project(Phoenix.LiveView.Socket.t(), %{optional(String.t()) => term()}) ::
          Phoenix.LiveView.Socket.t()
  def select_project(socket, %{"path" => value}) do
    socket = clear_create_intent(socket)

    if DraftScope.workspace_point?(value) do
      open_workspace(socket, value)
    else
      request_open(socket, value, gettext("Directory does not exist: %{path}", path: value))
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Synchronous activation (handle_params/3)
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Activates selection `value` from the ALREADY-LOADED roster.

  A workspace point (or the transient raw-path case while a resolution is in
  flight) becomes the page's selection: `active_project_path` is the value,
  `active_project` is `%{name:, point:, path: nil}` (a workspace owns no OS path
  of its own), the workspace edit drafts reset and every per-checkout fact
  (project settings) is cleared.

  The task mode is settled by the ACTIVATION INTENT:

    * `create_project/2` (`@create_intent` set) KEEPS the genesis mode — the
      user asked for a new codebase — through the shared entry-aware rule
      (`TaskSubmit.settle_ui_mode/3`): genesis survives when the created
      workspace's entry resolves a primary member path (the core routes genesis
      to that primary member) and settles to `"evolve_simple"` when it does not.

    * Every other activation is a plain OPEN of an EXISTING project, where
      genesis is not a default (it is a create-project choice, and the page's
      pre-project default mode is `"genesis_new"`): a leftover genesis mode
      settles to `"evolve_simple"` through the conservative settle
      (`TaskSubmit.settle_ui_mode/2`, no entry).

  An explicitly CHOSEN genesis mode in the task form is not touched here — that
  path settles through `TaskSubmit.settle_ui_mode/3` in its own event handler.
  Only when the viewed node is LOCAL and the selected workspace has a primary
  member path does it re-read that member's `genesis.toml`; nothing else reads
  the filesystem or blocks.
  """
  @spec activate(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def activate(socket, value) when is_binary(value) and value != "" do
    point = if DraftScope.workspace_point?(value), do: value, else: nil
    entry = Workspace.entry(socket.assigns[:projects] || [], point)

    socket =
      socket
      |> assign(%{
        active_project_path: value,
        active_project: %{
          name: Workspace.display_name(entry, point || value),
          point: point,
          path: nil
        },
        project_palette_open: false,
        palette_mode: :menu,
        palette_search: "",
        palette_selected_index: 0,
        show_project_settings: false
      })
      |> settle_task_mode()

    if socket.assigns[:current_node] == node() and is_binary(Workspace.primary_path(entry)) do
      Project.refresh_config(socket, true)
    else
      socket
    end
  end

  def activate(socket, _value), do: socket

  # Settles the page's task mode for the activation that just happened (the
  # selection assigns are already applied, so `Workspace.selected/1` reads the
  # NEW entry). The create intent is CONSUMED here — one-shot, cleared whether
  # or not it was set — so a later plain activation can never inherit it.
  defp settle_task_mode(socket) do
    create_intent? = socket.assigns[@create_intent] == true
    socket = clear_create_intent(socket)

    mode =
      if create_intent? do
        # A project CREATED from the palette keeps genesis: the entry-aware
        # settle still applies (the created workspace's primary member runs it).
        TaskSubmit.settle_ui_mode(
          socket.assigns[:task_mode],
          socket.assigns[:active_project_path],
          Workspace.selected(socket.assigns)
        )
      else
        # A plain OPEN of an existing project: conservative settle, so a
        # leftover genesis mode always becomes `"evolve_simple"`.
        TaskSubmit.settle_ui_mode(
          socket.assigns[:task_mode],
          socket.assigns[:active_project_path]
        )
      end

    # An unchanged mode (a legitimate non-workspace genesis mode included) and
    # its info line survive activation untouched.
    if mode == socket.assigns[:task_mode] do
      socket
    else
      socket
      |> assign(:task_mode, mode)
      |> assign(:task_mode_info, mode_info_message(mode))
    end
  end

  defp clear_create_intent(socket) do
    if socket.assigns[@create_intent] do
      assign(socket, @create_intent, nil)
    else
      socket
    end
  end

  @doc """
  Builds the ordinary project overview URL, preserving the target node and raw
  selection but not the previous page's close, palette or compose intent.
  """
  def overview_url(node_id, project_value) do
    WorkbenchComponent.navigation_path("/projects", node_id, project: project_value)
  end

  defp close_palette(socket) do
    socket
    |> assign(:project_palette_open, false)
    |> assign(:palette_mode, :menu)
    |> assign(:palette_search, "")
    |> assign(:palette_selected_index, 0)
  end
end
