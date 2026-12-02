defmodule EvoGit.VCT do
  @moduledoc """
  The Virtual Context Tree (VCT) link store.

  The VCT is a namespace layered over local OS paths: a link binds a canonical
  VCT point (`vct:///projects/foo`, see `EvoGit.VCT.Path`) to an absolute OS
  path (see `EvoGit.VCT.Link`). The link TABLE is authoritative store state,
  while the VCT root `<data_dir>/vct` is a REAL git repository (see
  `EvoGit.VCT.Root`) in which every link is MATERIALIZED (see
  `EvoGit.VCT.Materialize`): a project or reserved link as a SYMLINK to its OS
  path, and a workspace as a REAL DIRECTORY of member symlinks. That tree is a
  DERIVED best-effort mirror — a link's OS path is never required to exist and a
  filesystem failure never fails a mutation or boot.

  This GenServer owns the link table (rules in `EvoGit.VCT.Table`, persisted in
  the SQLite task store's `vct_links` table) and the GLOBAL context file
  (`<data_dir>/vct/CONTEXT.md`) with its local git history. Its helpers live
  beside it as INTERNAL modules: `EvoGit.VCT.Call` (transport + broadcast),
  `EvoGit.VCT.Links` (loading, validation, listing, resolution, removal and the
  persist-plus-broadcast funnel), `EvoGit.VCT.Workspaces` (workspace reads),
  `EvoGit.VCT.WorkspaceAdmin` (workspace mutations), `EvoGit.VCT.Backfill` (the
  boot project→workspace backfill), `EvoGit.VCT.WorkspaceEntry` (the ONE member
  pass and the flat entry), `EvoGit.VCT.ExecutableLocation` (point → executable
  location), `EvoGit.VCT.GlobalContext`, `EvoGit.VCT.Root` and
  `EvoGit.VCT.Materialize`.

  ## Project, workspace and reserved (system) links

  A point under `vct:///projects/<name>` is a PROJECT link: it is what
  `projects/1` and `search/2` list, what the cap evicts, and what a workspace
  member names.

  A point under `vct:///workspaces/<slug>` is a WORKSPACE link: the project
  unit — one IMMUTABLE `slug` (= the point's last segment), one editable display
  `name`, an optional `description` and an ORDERED member list of at least one
  git repository (`create_workspace/…`, `rename_workspace/2`,
  `add_workspace_member/…`, `workspace_entries/1,2`, `workspace_for_path/1`). A
  workspace is neither a project nor a reserved link: the cap never evicts it
  and workspaces never nest.

  Every other point (`vct:///`, `vct:///projects`, any other top-level
  namespace) is a RESERVED (system) link: invisible to `projects/1`/`search/2`,
  never evicted, and `forget/1` refuses it.

  ## Client reads are TOTAL

  Every read resolves a missing/dead server to its documented value instead of
  raising: a LIST or SCALAR read answers its empty shape, while an error-union
  read answers `{:error, :vct_unavailable}`. A `{:error, :not_found}` therefore
  means ONE thing — the row genuinely does not exist.

  ## Instance seam and broadcasts

  `server/0` is read at CALL time from the `:evogit_vct_server` process
  dictionary key, falling back to the registered singleton `__MODULE__`. Every
  successful link mutation publishes exactly ONE `{:vct_updated, node()}` on
  `"vct"` through the `:pubsub` instance (default `EvoGit.PubSub`).
  """

  use GenServer

  require Logger

  alias EvoGit.VCT.Backfill
  alias EvoGit.VCT.Call
  alias EvoGit.VCT.ExecutableLocation
  alias EvoGit.VCT.GlobalContext
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Links
  alias EvoGit.VCT.Materialize
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Root
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceAdmin
  alias EvoGit.VCT.Workspaces

  @server_key :evogit_vct_server

  @type state :: %{
          name: term(),
          data_dir: String.t(),
          vct_dir: String.t(),
          store: term(),
          pubsub: term(),
          links: [Link.t()]
        }

  @typedoc """
  A link value object — the shape most reads return.

  See `EvoGit.VCT.Link` for the fields (`point`, `path`, `name`, `kind`,
  `last_opened_at`, `members`, `description`); `workspace?/1` classifies it.
  """
  @type t :: Link.t()

  @typedoc """
  A canonical VCT point — the formatted `vct:///…` URL.

  The ONE spelling shared by a link's `point`, a workspace point and a member
  ref's `point`. A point is a NAMESPACE ADDRESS, never an OS path.
  """
  @type point :: EvoGit.VCT.Path.point()

  @typedoc """
  Every failure reason this module's error tuples carry.

  The validation/state reasons (`:invalid_point`, `:invalid_path`,
  `:relative_path`, `:invalid_name`, `:invalid_members`, `:invalid_content`,
  `:not_found`, `:not_a_workspace`, `:not_a_link`, `:invalid_link`,
  `:reserved_point`, `:nested`, `:cap_reached`), the persistence reason
  `:store_unavailable` and the TRANSPORT reason `:vct_unavailable` — the last
  one meaning only "no VCT server answered", never "no such row".
  """
  @type error_reason ::
          :not_found
          | :vct_unavailable
          | :invalid_point
          | :not_a_workspace
          | :not_a_link
          | :invalid_link
          | :nested
          | :cap_reached
          | :store_unavailable
          | :reserved_point
          | :relative_path
          | :invalid_path
          | :invalid_name
          | :invalid_members
          | :invalid_content
          | :no_members
          | :invalid_slug
          | :slug_taken
          | :member_exists
          | :member_not_found
          | :last_member
          | :invalid_member_order
          | {:invalid_name, term()}
          | {:member_is_workspace, point()}
          | {:invalid_member, member_ref()}

  @typedoc """
  A workspace resolved against the CURRENT link table.

    * `:workspace` — the workspace link itself;
    * `:members` — the member links that resolve, in stored member order;
    * `:missing` — the STORED member refs that resolve to nothing (a member's
      target need not exist);
    * `:nested` — the STORED member refs that resolve to a WORKSPACE (never
      expanded: workspaces do not nest).
  """
  @type workspace_resolution :: %{
          workspace: t(),
          members: [t()],
          missing: [member_ref()],
          nested: [member_ref()]
        }

  @typedoc """
  A workspace member ref exactly as STORED: a STRING-KEYED map carrying ALL FOUR
  keys `"id"`, `"role"`, `"point"` and `"path"` (at least one of the latter two
  non-nil). `"id"` is stable for the life of the membership; `"role"` is
  `"primary"` (the first member) or `"member"`. Order is significant and a
  member's target need not exist.
  """
  @type member_ref :: Link.member_ref()

  @typedoc """
  ONE resolved workspace member, flattened for consumers that only display or
  address it.

    * `:id` — the member's stable id;
    * `:role` — `"primary"` or `"member"`;
    * `:name` — the resolved link's display name;
    * `:path` — the resolved link's absolute OS path, or `nil`;
    * `:point` — the resolved link's canonical point.
  """
  @type member_entry :: %{
          id: String.t(),
          role: String.t(),
          name: String.t(),
          path: String.t() | nil,
          point: point() | nil
        }

  @typedoc """
  ONE workspace with every member flattened into a `t:member_entry/0` — the
  `workspace_entries/1,2` shape.

    * `:slug` — the immutable point last segment;
    * `:name` — the editable display name;
    * `:description` — free-form text or `nil`;
    * `:point` — the workspace's canonical point;
    * `:path` — its materialized directory (`<vct_dir>/workspaces/<slug>`), or
      `nil` when the point cannot be resolved;
    * `:members` — the resolved members, in STORED member order;
    * `:missing` — the normalized STORED refs that resolve to nothing;
    * `:nested` — the normalized STORED refs naming another workspace (never
      expanded).
  """
  @type workspace_entry :: %{
          slug: String.t(),
          name: String.t(),
          description: String.t() | nil,
          point: point(),
          path: String.t() | nil,
          members: [member_entry()],
          missing: [member_ref()],
          nested: [member_ref()]
        }

  ## Client API

  @doc """
  Resolves the VCT server name for the CURRENT process.

  Reads the `:evogit_vct_server` process dictionary key at CALL time (an
  isolated instance started with a custom `:name`), else `__MODULE__`.
  """
  @spec server() :: term()
  def server, do: Process.get(@server_key) || __MODULE__

  @doc """
  Starts the link store.

  ## Options

    * `:name` — registered name (default `__MODULE__`)
    * `:data_dir` — data directory holding the `vct/` folder (default
      `Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())`)
    * `:store` — the task store owning the `vct_links` table (default `EvoGit.Store`)
    * `:system_links` — host-declared RESERVED links to ensure at boot: a list of maps
      or keyword lists with `:point`, `:path` and an optional `:name` (default `[]`)
    * `:pubsub` — the PubSub instance `"vct"` notifications are broadcast on
      (default `EvoGit.PubSub`); tests pass an ISOLATED instance so their
      `refute_receive` windows observe only this server's broadcasts

  Each `:system_links` entry is merged with `EvoGit.VCT.Table.ensure_link/4`
  IN ORDER, so boot is idempotent: an already-linked point/path is a no-op, a
  changed path re-points, a path moved between points is moved; a malformed
  entry is skipped with a `Logger.warning` (boot never fails). Then
  `EvoGit.VCT.Backfill.apply_safe/1` turns every project link no workspace
  references into a single-member workspace. The table is persisted ONLY when
  one of those steps changed it, a change broadcasts exactly ONE
  `{:vct_updated, node()}`, and a persist failure is logged and leaves the
  LOADED table in state, so memory and the database never disagree.

  A boot that cannot READ the table is UNKNOWN, never empty: the merge, the
  backfill, the persist and the materialization are all skipped, `links` stays
  `[]` for reads, the state carries `loaded?: false`, and every mutation
  answers `{:error, :store_unavailable}` until a boot reads it again.
  A store row the decoder cannot understand is PRESERVED verbatim (it rides the
  state and is written back on every persist), never deleted.
  ONE carve-out: a system link NEVER takes over an OS path owned by a PROJECT
  link — such an entry is skipped (logged at info, expected host state), while
  a reserved→reserved move is still performed.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the maximum number of PROJECT links the table may hold.

  `100` by default, overridable through the app env `:vct_max_projects` (a
  non-positive or non-integer value falls back to the default). RESERVED
  (system) links are always retained and never count against this cap.
  """
  @spec max_projects() :: pos_integer()
  def max_projects, do: Links.max_projects()

  @doc """
  Returns the VCT root directory (`<data_dir>/vct`) of the running instance.

  This is the root of the materialized tree and its git repository. The
  process-free fallback resolves the `:data_dir` application env (the test
  seam) through `EvoGit.VCT.Root.default_dir/0`, so an isolated instance
  answers its OWN root, never the global default.
  """
  @spec root_dir() :: String.t()
  def root_dir, do: Call.call(server(), :root_dir, Root.default_dir())

  @doc """
  Returns the path of `point` inside the VCT root.

  `vct:///workspaces/foo` maps to `<root>/workspaces/foo`, and the root point
  `vct:///` maps to the root itself. The path is computed purely by
  `EvoGit.VCT.Path.physical_path/2`, so it NEVER requires the path to exist —
  it is safe to ask after a failed materialization. A non-point or unparseable
  input is `{:error, :invalid_point}`; a dead VCT server `{:error, :vct_unavailable}`.
  """
  @spec physical_path(term()) :: {:ok, String.t()} | {:error, :invalid_point | :vct_unavailable}
  def physical_path(point),
    do: Call.call(server(), {:physical_path, point}, {:error, :vct_unavailable})

  @doc """
  Returns the OS path a project or reserved link points at (its symlink target).

  Accepts a VCT point (`vct:///…` binary or `%EvoGit.VCT.Path{}`) or an exact
  OS path. A WORKSPACE point is `{:error, :not_a_link}` — a workspace owns no OS
  path; an unparseable `vct:` input is `{:error, :invalid_point}`, a point or
  path with no row is `{:error, :not_found}`, and a dead VCT server is
  `{:error, :vct_unavailable}` — never `:not_found`, reserved for a genuine
  absence.
  """
  @spec link_target(term()) ::
          {:ok, String.t()}
          | {:error, :not_a_link | :not_found | :invalid_point | :vct_unavailable}
  def link_target(point_or_os_path),
    do: Call.call(server(), {:link_target, point_or_os_path}, {:error, :vct_unavailable})

  @doc """
  Resolves a VCT POINT to the location a process can execute in
  (`docs/vct-links.md` §3, §6).

  This is the ONE point resolution shared by task admission
  (`EvoGit.TaskRegistry.RuntimeOpts`) and interactive-session start, so both
  execute a point the same way.

  - the returned `:point` is the CANONICAL spelling from the link row, never the
    caller's spelling;
  - a WORKSPACE point is a WORKSPACE RUN (`workspace?: true`): `:path` is the
    workspace's physical directory inside the VCT root (one symlink per member
    plus the workspace's own `CONTEXT.md`), and each of the run's agents works
    in its own private WORKSPACE directory above its own member worktrees;
  - every other link (project, reserved system link) runs in the OS path it
    binds (`workspace?: false`);
  - `:path` is best effort — the tree is reconciled (best effort, total) before
    a workspace point is handed over, and the path is never required to exist;
  - any failure (no row, an unparseable point, a dead VCT server, `:not_a_link`
    on a workspace whose directory cannot be resolved, …) answers exactly
    `{:error, :vct_link_unresolvable}` — callers never have to know which
    sub-step failed;
  - TOTAL, never raises: a term that is not a `"vct:…"` binary and not a
    `%EvoGit.VCT.Path{}` (an ordinary OS path included) is
    `{:error, :vct_link_unresolvable}` — this function resolves POINTS only.
  """
  @spec executable_location(term()) ::
          {:ok, %{point: VctPath.point(), path: String.t(), workspace?: boolean()}}
          | {:error, :vct_link_unresolvable}
  def executable_location(point), do: ExecutableLocation.locate(point)

  @doc """
  Synchronizes the whole materialized tree with the link table.

  Runs `EvoGit.VCT.Materialize.reconcile/2` — the ONE idempotent whole-tree
  sync — at boot (after the `:system_links` merge) and is callable by tests.
  The link table stays authoritative: this is best effort and answers `:ok`
  even on a symlink-less or read-only host.
  """
  @spec reconcile() :: :ok
  def reconcile, do: Call.call(server(), :reconcile, :ok)

  @doc """
  Links an absolute OS path, returning the created or refreshed link.

  `path` must be an absolute OS path (`{:error, :relative_path}` otherwise) and
  is normalized (trimmed, trailing separators dropped). It is NEVER required to
  exist on disk, and nothing is created at that OS path; the link itself is
  materialized best effort as a symlink inside the VCT root (`physical_path/1`).

  ## Options

    * `:name` — display name (a blank or absent name keeps the derived basename)

  Registering an already-linked OS path is idempotent: it refreshes
  `last_opened_at` (and a non-blank `:name`) and KEEPS its point. A new path
  that matches the name and point basename of a link whose recorded OS path is
  gone RE-POINTS that link (same point, new path) instead of accumulating a
  second one — the portability rule for a link table carried across machines.

  Returns `{:ok, link}` or `{:error, reason}` (`:relative_path`,
  `:invalid_path`, `{:invalid_name, term}`, a store error, `:vct_unavailable`).
  """
  @spec link(String.t(), keyword()) :: {:ok, t()} | {:error, error_reason()}
  def link(path, opts \\ []) when is_list(opts),
    do: Call.call(server(), {:link, path, opts}, {:error, :vct_unavailable})

  @doc """
  Ensures `path` is linked at exactly `point` — the POINT-first rule used for
  reserved (system) links.

  `point` must be a valid VCT point (`"vct:..."` binary or `%EvoGit.VCT.Path{}`,
  `{:error, :invalid_point}` otherwise) and is canonicalized; `path` follows the
  rules of `link/2` (`{:error, :relative_path}` / `{:error, :invalid_path}`)
  and is NEVER required to exist on disk — a reserved link may point at a path
  that is absent (e.g. before a runtime checkout is provisioned).

  ## Options

    * `:name` — display name; a non-blank name always wins, an absent/blank one
      keeps the existing name (or the OS-path basename when inserting)

  The link is deterministic and idempotent (`EvoGit.VCT.Table.ensure_link/4`):

    * the same point already holding the same OS path is a NO-OP — the existing
      link is returned and nothing is persisted, broadcast or re-timestamped;
    * the point holding a DIFFERENT path is re-pointed to `path` (point and
      `last_opened_at` kept, a row linking that path elsewhere removed);
    * the path linked at ANOTHER point is MOVED to `point` (path, name and
      `last_opened_at` preserved) so one OS path never has two rows;
    * otherwise a new link is inserted at `point`.

  This is the DELIBERATE point-first override path, so it has NO no-steal guard: a
  caller that names a point (such as
  `EvoGit.SelfReflectiveSource.ensure_link/0`) re-points the path as asked. The
  single exception lives in the boot-time `:system_links` merge
  (`EvoGit.VCT.Links.merge_system_links/2`), which refuses to move an OS path
  owned by a PROJECT link onto a system link's point.

  Only a real change persists the whole table and broadcasts
  `{:vct_updated, node()}`, and a failed persist leaves the table untouched.
  Returns `{:ok, link}` or `{:error, reason}` (the validation errors above, a
  store error, or `:vct_unavailable`).
  """
  @spec ensure_link(String.t() | VctPath.t(), String.t(), keyword()) ::
          {:ok, t()} | {:error, error_reason()}
  def ensure_link(point, path, opts \\ []) when is_list(opts),
    do: Call.call(server(), {:ensure_link, point, path, opts}, {:error, :vct_unavailable})

  @doc """
  Creates or REPLACES a WORKSPACE link (`vct:///workspaces/<slug>`) over `members`.

  `name` must be a non-blank binary (`{:error, :invalid_name}`) and its SLUGIFIED form
  (`EvoGit.VCT.Table.point_segment/1`) becomes the immutable slug unless
  `opts[:slug]` pins one (`{:error, :invalid_slug}` when that is not a single
  valid segment). `members` is an ORDERED list of member refs (maps carrying
  `"point"` and/or `"path"`, see `EvoGit.VCT.Link.member/1`); a non-list or
  empty value is `{:error, :no_members}`. `description` (or `opts[:description]`) is
  free-form, blank normalized to `nil`.

  IDEMPOTENT UPSERT by point, the seed/dashboard path: the same slug REPLACES
  name, description and members IN PLACE (preserving `last_opened_at`), while an
  unchanged payload is a strict NO-OP. Workspaces are UNCAPPED. Validation
  errors propagate verbatim (`{:member_is_workspace, point}`,
  `{:invalid_member, ref}`, `:invalid_members`); returns `{:ok, link}` or `{:error, reason}`.
  """
  @spec create_workspace(term(), term()) :: {:ok, t()} | {:error, error_reason()}
  def create_workspace(name, members),
    do:
      Call.call(server(), {:create_workspace, name, nil, members, []}, {:error, :vct_unavailable})

  # The LEGACY `(name, members, opts)` shape (the `mix vct.workspace` CLI and
  # `RemoteAPI.create_workspace/3`): its `:description` option becomes the
  # description argument, exactly like the pre-slug contract.
  @spec create_workspace(term(), term(), term()) :: {:ok, t()} | {:error, error_reason()}
  def create_workspace(name, members, opts) when is_list(members) and is_list(opts),
    do:
      Call.call(
        server(),
        {:create_workspace, name, Keyword.get(opts, :description), members, opts},
        {:error, :vct_unavailable}
      )

  def create_workspace(name, description, members) when is_list(members),
    do:
      Call.call(
        server(),
        {:create_workspace, name, description, members, []},
        {:error, :vct_unavailable}
      )

  @spec create_workspace(term(), term(), term(), keyword()) ::
          {:ok, t()} | {:error, error_reason()}
  def create_workspace(name, description, members, opts)
      when is_list(members) and is_list(opts),
      do:
        Call.call(
          server(),
          {:create_workspace, name, description, members, opts},
          {:error, :vct_unavailable}
        )

  @doc """
  Renames a workspace (display name ONLY).

  Resolves `key` (a workspace point/`%Path{}` or a bare workspace name),
  normalizes the new display name (blank → `{:error, :invalid_name}`) and
  updates ONLY `name`: the point, its slug, the members and `last_opened_at`
  are untouched. The same name is a NO-OP. Returns `{:ok, entry}` (the flat
  `t:workspace_entry/0`) or an error (`:not_found`, `:not_a_workspace`,
  `:invalid_point`, `:invalid_name`, a store error, `:vct_unavailable`).
  """
  @spec rename_workspace(term(), term()) :: {:ok, workspace_entry()} | {:error, error_reason()}
  def rename_workspace(key, name),
    do: Call.call(server(), {:rename_workspace, key, name}, {:error, :vct_unavailable})

  @doc """
  Repairs a workspace's POINT SLUG (`vct:///workspaces/<slug>`).

  The slug is the point's LAST SEGMENT and therefore the `vct_links` PRIMARY
  KEY, so this is the ONLY way to fix a workspace that a boot backfill minted
  under a wrong/mismatched slug. Resolves `key` (a workspace point/`%Path{}` or
  a bare workspace name), validates `new_slug` as ONE canonical `vct:///`
  segment (`{:error, :invalid_slug}` for a blank, non-binary, multi-segment or
  whitespace-bearing slug) and replaces ONLY the point: `name`, `description`,
  `members` (ids, order and the positional `"primary"` role) and
  `last_opened_at` are preserved verbatim. The old
  `<vct_dir>/workspaces/<old_slug>` directory is removed and the new one
  materialized.

  Persisted task references are repointed BEST EFFORT after the row is
  committed: `tasks.linked_workspace_point` plus the `$.vct_point`,
  `$.workspace_point` and `$.workspace.point` JSON keys of `tasks.opts` where
  they still name the old point (`EvoGit.Store.relink_workspace_point/2`). A
  failed repoint logs one warning and never fails the reply — the link table is
  authoritative.

  The SAME slug is a NO-OP. Returns `{:ok, entry}` (the flat
  `t:workspace_entry/0`) or an error (`:not_found`, `:not_a_workspace`,
  `:reserved_point`, `:invalid_slug`, `:slug_taken`, `:store_unavailable`,
  `:vct_unavailable`).
  """
  @spec change_workspace_slug(term(), term()) ::
          {:ok, workspace_entry()} | {:error, error_reason()}
  def change_workspace_slug(key, new_slug),
    do:
      Call.call(
        server(),
        {:change_workspace_slug, key, new_slug},
        {:error, :vct_unavailable}
      )

  @doc """
  Sets a workspace's `description` (blank → `nil`). The same value is a NO-OP.
  Returns `{:ok, entry}` or an error.
  """
  @spec set_workspace_description(term(), term()) ::
          {:ok, workspace_entry()} | {:error, error_reason()}
  def set_workspace_description(key, description),
    do:
      Call.call(
        server(),
        {:set_workspace_description, key, description},
        {:error, :vct_unavailable}
      )

  @doc """
  Adds ONE member ref to a workspace (appended, or at `opts[:position]`).

  The primary is POSITIONAL: a member inserted at position 0 becomes
  `"primary"` and demotes the previous primary to `"member"`; any other
  position appends a `"member"`. Either way the new member gets a freshly
  minted, collision-checked id and existing ids never change. A ref naming an
  already-present repository — the same non-nil point, the same normalized
  path, or a point resolving to that path — is `{:error, :member_exists}`.
  Returns `{:ok, entry}` or an error.
  """
  @spec add_workspace_member(term(), term(), keyword()) ::
          {:ok, workspace_entry()} | {:error, error_reason()}
  def add_workspace_member(key, ref, opts \\ []) do
    Call.call(server(), {:add_workspace_member, key, ref, opts}, {:error, :vct_unavailable})
  end

  @doc """
  Removes a member selected by id, point, absolute path or a ref map.

  The selector resolves FIRST; an unknown member is `{:error, :member_not_found}`
  and removing the last remaining member is `{:error, :last_member}`. When the
  primary is removed the first remaining member is promoted. Returns
  `{:ok, entry}` or an error.
  """
  @spec remove_workspace_member(term(), term()) ::
          {:ok, workspace_entry()} | {:error, error_reason()}
  def remove_workspace_member(key, member_id_or_ref),
    do:
      Call.call(
        server(),
        {:remove_workspace_member, key, member_id_or_ref},
        {:error, :vct_unavailable}
      )

  @doc """
  Reorders a workspace's members.

  `member_ids` must be an exact PERMUTATION of the current member ids
  (`{:error, :invalid_member_order}` otherwise). Roles are POSITIONAL: the
  member at index 0 is `"primary"` and every other member is `"member"`, so a
  reorder that moves the primary away promotes the new first member. Ids,
  points and paths travel unchanged; an unchanged order is a NO-OP. Returns
  `{:ok, entry}` or an error.
  """
  @spec reorder_workspace_members(term(), term()) ::
          {:ok, workspace_entry()} | {:error, error_reason()}
  def reorder_workspace_members(key, member_ids),
    do:
      Call.call(
        server(),
        {:reorder_workspace_members, key, member_ids},
        {:error, :vct_unavailable}
      )

  @doc """
  Deletes a workspace link row (members and their links stay untouched).

  Resolves `key` to a workspace and removes only its row. Returns `:ok` or an
  error (`:not_found` when unknown, a store error, `:vct_unavailable`).
  """
  @spec delete_workspace(term()) :: :ok | {:error, error_reason()}
  def delete_workspace(key),
    do: Call.call(server(), {:delete_workspace, key}, {:error, :vct_unavailable})

  @doc """
  Returns the workspace that owns a repository path or member point.

  A workspace point answers its own entry; a member point (stored or resolved)
  answers the owning workspace's entry (newest first on ties); an absolute OS
  path matches a member repo path exactly or as a path-boundary descendant
  (the LONGEST matching member path wins, newest workspace on ties). Anything
  else is `{:error, :not_found}`. An unreachable server is
  `{:error, :vct_unavailable}`.
  """
  @spec workspace_for_path(term()) ::
          {:ok, workspace_entry()} | {:error, :not_found | :vct_unavailable}
  def workspace_for_path(path_or_point),
    do: Call.call(server(), {:workspace_for_path, path_or_point}, {:error, :vct_unavailable})

  @doc """
  Returns every WORKSPACE link, newest first (`last_opened_at` descending,
  `nil` LAST).

  Workspaces are neither project links nor reserved links, so this is the
  only listing that returns them.

  ## Options

    * `:limit` — positive integer cap on the returned list
  """
  @spec workspaces(keyword()) :: [t()]
  def workspaces(opts \\ []) when is_list(opts), do: Call.call(server(), {:workspaces, opts}, [])

  @doc """
  Resolves a workspace and its members against the CURRENT link table.

  This is the LINK-STRUCT form; `workspace_entries/2` answers the same facts
  with each member flattened into a `t:member_entry/0`. Accepts a workspace
  POINT (a `vct:///workspaces/<name>` binary or `%EvoGit.VCT.Path{}`) or a BARE
  workspace name (matched against the point segment or the display name, newest
  wins). An EXISTING non-workspace link is `{:error, :not_a_workspace}`, an
  absent workspace `{:error, :not_found}`, an unusable key
  `{:error, :invalid_point}` and an unreachable server
  `{:error, :vct_unavailable}` — never `:not_found`.

  Returns `{:ok, %{workspace: link, members: [...], missing: [...], nested:
  [...]}}`: members are resolved IN STORED ORDER with
  `EvoGit.VCT.Table.member_link/2`, an unresolvable ref and a ref naming
  another workspace landing in `:missing`/`:nested` as the STORED ref.
  """
  @spec workspace_members(String.t() | VctPath.t()) ::
          {:ok, workspace_resolution()}
          | {:error, :not_found | :not_a_workspace | :invalid_point | :vct_unavailable}
  def workspace_members(point_or_name),
    do: Call.call(server(), {:workspace_members, point_or_name}, {:error, :vct_unavailable})

  @doc """
  Returns the WORKSPACE links whose membership covers `project`, newest first
  (`[]` when none, or when the argument names nothing usable).

  `project` may be:

    * a PROJECT point — `vct:///projects/<name>` as a binary or a
      `%EvoGit.VCT.Path{}`;
    * a BARE project name — a binary with no `vct:` prefix and no leading
      separator/drive, derived to `vct:///projects/<Table.point_segment/1>`;
    * an ABSOLUTE OS path.

  The candidate is matched as BOTH a point and an OS path (a project link
  contributes its point for its path and its path for its point), so a member
  that names either form of the same project matches. A workspace whose member
  names a missing link still covers it: membership is metadata, not a
  filesystem probe.
  """
  @spec workspaces_for(term()) :: [t()]
  def workspaces_for(project), do: Call.call(server(), {:workspaces_for, project}, [])

  @doc """
  Returns `true` when `point` is a WORKSPACE point
  (`vct:///workspaces/<name>` and anything nested below it).

  The TOTAL, PROCESS-FREE delegate to `EvoGit.VCT.Table.workspace_point?/1`:
  it reads no link table, needs no running VCT and never raises — an
  unparseable, non-path or `nil` input is `false`. This is the predicate the
  execution guard uses on a raw path-like argument.
  """
  @spec workspace_point?(term()) :: boolean()
  def workspace_point?(point), do: Table.workspace_point?(point)

  @doc """
  Returns every PROJECT link, newest first (`last_opened_at` descending, `nil`
  LAST).

  RESERVED (system) links are never listed — they are not part of the user's
  project list (use `resolve/1` or `link_for_path/1` to reach them).
  WORKSPACE links are excluded too unless `:include_workspaces` is `true`.

  ## Options

    * `:limit` — positive integer cap on the returned list (the table itself
      keeps up to `max_projects/0` project links)
    * `:include_workspaces` — `true` merges the WORKSPACE links into the
      result, sorted by the same recency rule (default `false`: projects only)
  """
  @spec projects(keyword()) :: [t()]
  def projects(opts \\ []) when is_list(opts), do: Call.call(server(), {:projects, opts}, [])

  @doc """
  Returns the links matching `query`, newest first.

  The match is a CASE-INSENSITIVE SUBSTRING search over the display name, the
  OS path and the VCT point — the autocomplete interface. A blank query matches
  every eligible link; a non-binary query matches none. RESERVED (system)
  links never appear, not even for a blank query. WORKSPACE links are
  searched only with `:include_workspaces` (a workspace has no OS path, so only
  its name and point can match).

  ## Options

    * `:limit` — positive integer cap on the returned list
    * `:include_workspaces` — `true` searches the WORKSPACE links as well and
      merges them with the project matches, sorted by the same recency rule
      (default `false`: projects only)
  """
  @spec search(term(), keyword()) :: [t()]
  def search(query, opts \\ []) when is_list(opts),
    do: Call.call(server(), {:search, query, opts}, [])

  @doc """
  Forgets a link by VCT point (`"vct:..."` binary or `%EvoGit.VCT.Path{}`), by
  OS path (any other binary), or by BARE WORKSPACE NAME.

  Returns `:ok`, `{:error, :not_found}`, `{:error, :invalid_point}` for an
  unparseable point, `{:error, :reserved_point}` when the key resolves to a
  RESERVED (system) link — whether the key is a reserved point (with or without
  a row) or the OS path of a reserved link — or another `{:error, reason}`.

  A WORKSPACE point is removable like any other non-reserved link point. A
  bare binary that matches no OS path falls back to a WORKSPACE lookup: a
  workspace whose point segment or display name equals it is removed (the
  newest wins when several match), and `{:error, :not_found}` when none does.
  """
  @spec forget(String.t() | VctPath.t()) :: :ok | {:error, error_reason()}
  def forget(key), do: Call.call(server(), {:forget, key}, {:error, :vct_unavailable})

  @doc """
  Resolves a VCT point (`"vct:..."` binary or `%EvoGit.VCT.Path{}`) — or an
  exact OS path — to its link.

  Operates over EVERY link, so RESERVED (system) links resolve exactly like
  project links, and a WORKSPACE POINT resolves to its workspace link. A
  workspace owns no OS path, so an OS-path lookup never answers a workspace
  (`{:error, :not_found}` unless a real file link holds that path).
  An unreachable VCT server answers `{:error, :vct_unavailable}`, never
  `:not_found`: absence of a row and absence of a server are different facts.
  """
  @spec resolve(String.t() | VctPath.t()) ::
          {:ok, t()} | {:error, :not_found | :invalid_point | :vct_unavailable}
  def resolve(point_or_path),
    do: Call.call(server(), {:resolve, point_or_path}, {:error, :vct_unavailable})

  @doc """
  Returns the link containing `os_path` (longest OS-path prefix, path-boundary
  aware), or `nil`.

  Operates over EVERY link, so a reserved (system) link answers for the paths
  underneath it. A WORKSPACE link has NO OS path, so it is never returned here
  (and never shadows a real file link), whatever the requested path.
  """
  @spec link_for_path(String.t()) :: t() | nil
  def link_for_path(os_path), do: Call.call(server(), {:link_for_path, os_path}, nil)

  @doc """
  Returns the canonical VCT URL for `relative_path` inside `repo_root`'s link,
  or `nil` when no link contains `repo_root` (or the relative path is invalid).

  Operates over EVERY link, so a path under a reserved (system) link yields a
  URL under that reserved point (e.g. `vct:///genesis-source/src`). A WORKSPACE
  link owns no OS path, so it never answers for a repo root and never yields a
  `vct:///workspaces/...` URL for a file — workspace points are grouping
  metadata, never file paths.
  """
  @spec vct_path_for(String.t(), String.t()) :: String.t() | nil
  def vct_path_for(repo_root, relative_path),
    do: Call.call(server(), {:vct_path_for, repo_root, relative_path}, nil)

  ## Batched reads

  # Two reads a per-item caller would otherwise turn into an N+1: ONE
  # `GenServer.call` returns a whole workspace roster with its members already
  # resolved, and ONE returns every VCT path of a repo.

  @doc """
  Returns EVERY workspace with its members already resolved — one
  `GenServer.call` for the whole roster, in the same order and through the same
  rules as `workspaces/1`.

  This is the batched companion of `workspace_members/1`: a roster screen that
  needs the members of every workspace must NOT call the single-workspace form
  once per entry.

  ## Options

    * `:limit` — positive integer cap applied to the WORKSPACE list, exactly
      like `workspaces/1`

  A dead or absent VCT server degrades to `[]`, like every other list read.
  """
  @spec workspace_entries(keyword()) :: [workspace_entry()]
  def workspace_entries(opts \\ []) when is_list(opts),
    do: Call.call(server(), {:workspace_entries, opts}, [])

  @doc """
  Resolves ONE workspace and its members against the CURRENT link table — the
  single-workspace form of `workspace_entries/1`, with exactly
  `workspace_members/1`'s acceptance and error rules (a workspace point or a
  bare name; `:not_found`, `:not_a_workspace`, `:invalid_point`,
  `:vct_unavailable`).

  The entry is the FLAT `t:workspace_entry/0` map; `:members` are
  `t:member_entry/0` maps in STORED order and `:missing`/`:nested` are the
  normalized stored refs, unexpanded. No option is currently defined.
  """
  @spec workspace_entries(String.t() | VctPath.t(), keyword()) ::
          {:ok, workspace_entry()}
          | {:error, :not_found | :not_a_workspace | :invalid_point | :vct_unavailable}
  def workspace_entries(key, opts) when is_list(opts),
    do: Call.call(server(), {:workspace_entry, key}, {:error, :vct_unavailable})

  @doc """
  Returns the canonical VCT URL of EVERY path in `relative_paths` inside
  `repo_root`'s link — ONE `GenServer.call` for the whole list.

  The containing link is resolved ONCE for `repo_root` and each relative path
  is then mapped through `EvoGit.VCT.Table.vct_path_for/2`, so the result
  carries exactly `length(relative_paths)` entries in INPUT order: `nil` means
  the repo is unlinked or that path escapes the link (the same rules as
  `vct_path_for/2`).

  The list is NEVER shortened: a dead or absent VCT server degrades to one `nil`
  per input path.
  """
  @spec vct_paths_for(String.t(), [String.t()]) :: [String.t() | nil]
  def vct_paths_for(repo_root, relative_paths) when is_list(relative_paths) do
    # Length-preserving degradation: ONE `nil` per input path, never a short list.
    fallback = Enum.map(relative_paths, fn _path -> nil end)
    Call.call(server(), {:vct_paths_for, repo_root, relative_paths}, fallback)
  end

  @doc """
  Returns the global context file path (`<vct_dir>/CONTEXT.md`).

  Total: with no reachable server it returns the default path computed from the
  configured data directory.
  """
  @spec global_context_path() :: String.t()
  def global_context_path,
    do: Call.call(server(), :global_context_path, GlobalContext.default_path())

  @doc """
  Returns the global context contents (`""` when absent or unreadable).
  """
  @spec global_context() :: String.t()
  def global_context, do: GlobalContext.read(global_context_path())

  @doc """
  Writes the global context verbatim.

  After a successful write with NON-BLANK content it lazily initializes the VCT
  directory as a git repository and commits the context files. A blank content
  never initializes a repository. Git failures are logged and never lose the
  written file.

  Broadcasts `{:vct_updated, node()}` on `"vct"` after a successful write.
  """
  @spec put_global_context(term()) :: :ok | {:error, error_reason()}
  def put_global_context(content),
    do: Call.call(server(), {:put_global_context, content}, {:error, :vct_unavailable})

  ## Server callbacks

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    Process.put(@server_key, name)

    data_dir =
      Keyword.get(opts, :data_dir) ||
        Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())

    vct_dir = Path.join(data_dir, "vct")

    # The VCT root (never a link point): a real git repository and root
    # `.gitignore`; TOTAL, so boot never fails on filesystem or git trouble.
    :ok = Root.ensure(vct_dir)

    store = Keyword.get(opts, :store, EvoGit.Store)
    pubsub = Keyword.get(opts, :pubsub, EvoGit.PubSub)

    # A FAILED read is UNKNOWN, never "no links": `loaded?: false` skips the
    # merge, the backfill, the persist AND the reconcile, and every mutation
    # then answers `{:error, :store_unavailable}` — persisting the empty cache
    # would delete rows that were never read.
    {loaded, preserved, loaded?} =
      case Links.load_table(store) do
        {:ok, links, preserved} ->
          {links, preserved, true}

        {:error, reason} ->
          Logger.warning(
            "VCT: the link table is UNKNOWN this boot (#{inspect(reason)}); " <>
              "skipping the backfill, the persist and the materialization"
          )

          {[], [], false}
      end

    state = %{
      name: name,
      data_dir: data_dir,
      vct_dir: vct_dir,
      store: store,
      pubsub: pubsub,
      links: loaded,
      preserved: preserved,
      loaded?: loaded?
    }

    state = if loaded?, do: boot_sync(state, opts), else: state

    # The link TABLE is authoritative; the tree under the root is a derived
    # best-effort mirror, so ONE reconcile brings it in line with `state.links` —
    # but only when that list IS the successfully loaded table.
    if loaded?, do: Materialize.reconcile(state.links, vct_dir)

    # AFTER `boot_sync/2` persisted the backfilled workspaces, so every workspace
    # named here really exists in the persisted table: legacy project tasks are
    # ANNOTATED (never re-shaped) with it. Best effort — boot never fails on it.
    if loaded?, do: EvoGit.VCT.TaskLinkage.link_all_safe(state.links, state.store)

    # A global context already on disk (a restored backup) may lack its lazy git
    # repository: sync it now instead of waiting for `put_global_context/1`.
    GlobalContext.sync_boot(GlobalContext.path_for(vct_dir))

    {:ok, state}
  end

  # The `:system_links` merge followed by the legacy-project backfill, with ONE
  # persist + ONE broadcast, only when the table actually changed. A failed
  # persist reverts the cache to the LOADED table: memory and the database must
  # never disagree, and boot must never fail.
  defp boot_sync(state, opts) do
    loaded = state.links

    {links, merged?} = Links.merge_system_links(loaded, Keyword.get(opts, :system_links, []))

    # Legacy single-repo projects become single-member workspaces, idempotently.
    {links, backfilled?} = Backfill.apply_safe(links)

    state = %{state | links: links}

    if merged? or backfilled? do
      case Links.persist(state.store, links, state.preserved) do
        :ok ->
          Links.broadcast_link_change(state.pubsub)
          state

        {:error, reason} ->
          Logger.warning("VCT: could not persist the link table: #{inspect(reason)}")
          %{state | links: loaded}
      end
    else
      state
    end
  end

  @impl true
  def handle_call({:link, path, opts}, _from, state),
    do: Links.handle_link(state, path, opts)

  def handle_call({:ensure_link, point, path, opts}, _from, state),
    do: Links.handle_ensure_link(state, point, path, opts)

  def handle_call({:create_workspace, name, description, members, opts}, _from, state),
    do: WorkspaceAdmin.handle_create(state, name, description, members, opts)

  def handle_call({:rename_workspace, key, name}, _from, state),
    do: WorkspaceAdmin.handle_rename(state, key, name)

  def handle_call({:change_workspace_slug, key, new_slug}, _from, state),
    do: EvoGit.VCT.SlugRepair.handle_change(state, key, new_slug)

  def handle_call({:set_workspace_description, key, description}, _from, state),
    do: WorkspaceAdmin.handle_set_description(state, key, description)

  def handle_call({:add_workspace_member, key, ref, opts}, _from, state),
    do: WorkspaceAdmin.handle_add_member(state, key, ref, opts)

  def handle_call({:remove_workspace_member, key, member}, _from, state),
    do: WorkspaceAdmin.handle_remove_member(state, key, member)

  def handle_call({:reorder_workspace_members, key, member_ids}, _from, state),
    do: WorkspaceAdmin.handle_reorder(state, key, member_ids)

  def handle_call({:delete_workspace, key}, _from, state),
    do: WorkspaceAdmin.handle_delete(state, key)

  def handle_call({:workspace_for_path, key}, _from, state),
    do: WorkspaceAdmin.handle_workspace_for_path(state, key)

  def handle_call({:workspaces, opts}, _from, state),
    do: {:reply, Workspaces.list(state.links, opts), state}

  # ONE call answers the whole roster: every workspace's members are resolved
  # against the same in-memory table, so the caller pays no per-workspace round
  # trip.
  def handle_call({:workspace_entries, opts}, _from, state),
    do: {:reply, Workspaces.entries(state.links, state.vct_dir, opts), state}

  def handle_call({:workspace_entry, key}, _from, state),
    do: {:reply, Workspaces.entry(state.links, state.vct_dir, key), state}

  def handle_call({:workspace_members, key}, _from, state),
    do: {:reply, Workspaces.resolve(state.links, key), state}

  def handle_call({:workspaces_for, project}, _from, state),
    do: {:reply, Workspaces.containing(state.links, project), state}

  def handle_call({:projects, opts}, _from, state),
    do: {:reply, Links.list(state.links, opts), state}

  def handle_call({:search, query, opts}, _from, state),
    do: {:reply, Links.search(state.links, query, opts), state}

  def handle_call({:forget, key}, _from, state),
    do: Links.handle_forget(state, key)

  def handle_call({:resolve, key}, _from, state),
    do: {:reply, Links.resolve(state.links, key), state}

  def handle_call({:link_for_path, os_path}, _from, state),
    do: {:reply, Links.link_for_path(state.links, os_path), state}

  # ONE pass: the containing link is resolved ONCE, then every relative path is
  # mapped through the pure `Table.vct_path_for/2` (which answers `nil` for a
  # `nil` link or an escaping path).
  def handle_call({:vct_path_for, repo_root, relative_path}, _from, state),
    do: {:reply, List.first(Links.vct_paths(state.links, repo_root, [relative_path])), state}

  def handle_call({:vct_paths_for, repo_root, relative_paths}, _from, state),
    do: {:reply, Links.vct_paths(state.links, repo_root, relative_paths), state}

  def handle_call(:root_dir, _from, state),
    do: {:reply, state.vct_dir, state}

  def handle_call({:physical_path, point}, _from, state),
    do: {:reply, VctPath.physical_path(state.vct_dir, point), state}

  def handle_call({:link_target, key}, _from, state),
    do: {:reply, Links.link_target(state.links, key), state}

  def handle_call(:reconcile, _from, state) do
    # Best effort: materialization NEVER changes the table or broadcasts. An
    # UNKNOWN table (`loaded?: false`) is never reconciled — pruning against an
    # empty list would wipe the derived tree of rows that were never read.
    if Map.get(state, :loaded?, true) do
      Materialize.reconcile(state.links, state.vct_dir)
    end

    {:reply, :ok, state}
  end

  def handle_call(:global_context_path, _from, state),
    do: {:reply, GlobalContext.path_for(state.vct_dir), state}

  def handle_call({:put_global_context, content}, _from, state) when is_binary(content) do
    case GlobalContext.write(GlobalContext.path_for(state.vct_dir), content) do
      :ok ->
        Links.broadcast_link_change(state.pubsub)
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:put_global_context, _content}, _from, state),
    do: {:reply, {:error, :invalid_content}, state}
end
