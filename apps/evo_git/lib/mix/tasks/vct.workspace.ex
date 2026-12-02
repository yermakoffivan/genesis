defmodule Mix.Tasks.Vct.Workspace do
  @moduledoc """
  Create, inspect and edit Virtual Context Tree (VCT) workspaces in the task database.

  A **workspace** GROUPS one or more projects (real git repositories): one `slug`, one editable
  display `name`, an optional `description` and an ORDERED member list of at
  least one git repository. Its point is `vct:///workspaces/<slug>` — the slug
  is pinned at creation and changes ONLY through `set-slug`, the repair path for
  a workspace a boot backfill minted under a wrong slug — so renaming a
  workspace moves no point, key or directory. A workspace owns no OS path of its
  own: its members do, and its materialized directory
  `<data_dir>/vct/workspaces/<slug>` holds one symlink per resolved member,
  named after the member's stable `id`.

  Every command goes through `EvoGit.VCT` — the same core surface the dashboard
  and the RPC mirror use (`create_workspace/4`, `rename_workspace/2`,
  `add_workspace_member/3`, `remove_workspace_member/2`,
  `reorder_workspace_members/2`, `delete_workspace/1`,
  `workspace_entries/1,2`) — so this task can never produce a row the runtime
  would not, and it never edits SQLite itself.

  ## Usage

      mix vct.workspace list [--data-dir <path>]

      mix vct.workspace show <name-or-point> [--data-dir <path>]

      mix vct.workspace create <name> --member <POINT_OR_PATH> [--member <POINT_OR_PATH> ...]
                                  [--description <text>] [--slug <slug>] [--data-dir <path>]

      mix vct.workspace rename <name-or-point> <new-name> [--data-dir <path>]

      mix vct.workspace set-slug <name-or-point> <new-slug> [--data-dir <path>]

      mix vct.workspace add-member <name-or-point> <POINT_OR_PATH> [--data-dir <path>]

      mix vct.workspace remove-member <name-or-point> <MEMBER_ID_OR_REF> [--data-dir <path>]

      mix vct.workspace reorder <name-or-point> <id,id,...> [--data-dir <path>]

      mix vct.workspace delete <name-or-point> [--data-dir <path>]

  `<name-or-point>` is a `vct:///workspaces/<slug>` point or a bare name (matched
  against the slug or the display name). `--data-dir` points at the directory
  holding `tasks.sqlite`; it defaults to
  `Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())`.

  ## Output

  `list` prints `Workspaces: <n>` — newest first, i.e. the
  `EvoGit.VCT.workspace_entries/1` order — followed by ONE block per workspace.
  `show` and every MUTATING command (`create`, `rename`, `add-member`,
  `remove-member`, `reorder`) print exactly one such block, so an operator sees
  the resulting state after the change:

      Workspace: vct:///workspaces/my-app
        slug: my-app
        name: My App
        description: two repos
        point: vct:///workspaces/my-app
        physical path: <data_dir>/vct/workspaces/my-app
        members (resolved, stored order):
          id: repo1 | role: primary | path: /work/repo1 | point: vct:///projects/repo1

  `description:` prints `(none)` when the workspace has none (or a blank one) and
  `physical path:` prints `<unavailable>` when the materialized directory cannot
  be computed. A stored member ref that resolves to nothing gets its own
  `MISSING: <stored ref> (id: <id>)` line and a ref naming another workspace
  (legacy nesting) a `NESTED:` line: a missing member is REPORTED, never
  dropped, and its id stays addressable by `remove-member` / `reorder`. `delete`
  prints one line naming the point it removed.

  ## Members

  `--member` (repeatable, at least once) and `add-member` take a `vct:///…`
  point or an OS path (a `~`-prefixed or relative path is expanded against the
  home / current working directory). A PATH member resolves to its project link
  once that repository is registered as a project (`vct:///projects/<name>`);
  registering is the dashboard's job, so an unlinked path is stored verbatim and
  reported as `MISSING:` until then. Nothing has to exist on disk: the core
  never probes a member's target, and workspaces never nest, so a workspace
  point is refused as a member.

  `--slug` pins the point segment AT CREATION; without it the slug is the
  slugified display name (`create "Web / App"` writes
  `vct:///workspaces/Web - App` while the display name stays as typed), and a
  later change is the `set-slug` repair path.
  `remove-member` takes a member id, a point or an absolute path; `reorder`
  takes the COMPLETE set of member ids as an exact permutation, comma separated,
  and never changes an id.

  ## Safety

  The task does NOT start the `:evo_git` application (no scheduler, no
  dashboard, no watcher). It boots a private, uniquely-named `EvoGit.Store`
  (`pool_size: 1`) and a private `EvoGit.VCT` on an isolated PubSub instance,
  points the `:evogit_vct_server` process-dictionary seam at that instance for
  the duration of the command, and stops the whole stack again before it
  returns. The configured database is therefore reached through the ordinary
  store/WAL path — bounded connections, the app's 30 s busy timeout — instead of
  hand-editing rows, so a concurrently running Genesis instance and its files
  keep working. The store auto-migrates, so a fresh `--data-dir` is created and
  initialized on demand.

  EVERY argument is validated BEFORE the store boots: a mistyped member ref, a
  bad `--slug` or a malformed `<id,id,...>` list raises without creating or
  migrating a database. A refusal from `EvoGit.VCT` raises with its real reason
  (plus `inspect/1` of it) instead of a generic message.

  ## Idempotence

  `create` is an UPSERT keyed by the workspace point: repeating the exact same
  command replaces the same row (same name, description, members and order,
  `last_opened_at` preserved) and prints byte-identical output, so it is safe to
  re-run as a seed step. A `rename` to the current name and a `reorder` to the
  current order are core-level no-ops that still print the block.
  """

  use Mix.Task

  @shortdoc "Create, inspect and edit VCT workspaces (list, show, create, rename, set-slug, add-member, remove-member, reorder, delete)"

  @requirements ["app.config"]

  alias EvoGit.VCT
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath

  @switches [member: :keep, description: :string, slug: :string, data_dir: :string]

  # `<subcommand>` => `{positional arity, internal tag}`. The arity, the human
  # argument list and the parser therefore cannot drift apart.
  @commands %{
    "list" => {0, :list},
    "show" => {1, :show},
    "create" => {1, :create},
    "rename" => {2, :rename},
    "set-slug" => {2, :set_slug},
    "add-member" => {2, :add_member},
    "remove-member" => {2, :remove_member},
    "reorder" => {2, :reorder},
    "delete" => {1, :delete}
  }

  @arguments %{
    "list" => "",
    "show" => "<name-or-point>",
    "create" => "<name>",
    "rename" => "<name-or-point> <new-name>",
    "set-slug" => "<name-or-point> <new-slug>",
    "add-member" => "<name-or-point> <POINT_OR_PATH>",
    "remove-member" => "<name-or-point> <MEMBER_ID_OR_REF>",
    "reorder" => "<name-or-point> <id,id,...>",
    "delete" => "<name-or-point>"
  }

  # The Ecto/DBConnection and PubSub runtime apps the private stack needs. The
  # xqlite driver app is started by Ecto itself when the repo starts
  # (`Ecto.Adapters.SQL.ensure_all_started/3`). Idempotent in a test context.
  @runtime_apps [:ecto_sql, :phoenix_pubsub]

  @impl Mix.Task
  def run(args) do
    {opts, argv, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Unknown or invalid option(s): #{inspect(invalid)}\n\n#{usage()}")
    end

    # Parse AND validate the whole command line before anything is booted: a
    # mistyped ref must never create/migrate a database.
    spec = argv |> command!() |> build_spec!(opts)
    data_dir = data_dir(opts)

    with_stack(data_dir, fn -> execute(spec, data_dir) end)
  end

  @doc false
  def usage do
    """
    Usage:
      mix vct.workspace list [--data-dir <path>]
      mix vct.workspace show <name-or-point> [--data-dir <path>]
      mix vct.workspace create <name> --member <POINT_OR_PATH> [--member <POINT_OR_PATH> ...] [--description <text>] [--slug <slug>] [--data-dir <path>]
      mix vct.workspace rename <name-or-point> <new-name> [--data-dir <path>]
      mix vct.workspace set-slug <name-or-point> <new-slug> [--data-dir <path>]
      mix vct.workspace add-member <name-or-point> <POINT_OR_PATH> [--data-dir <path>]
      mix vct.workspace remove-member <name-or-point> <MEMBER_ID_OR_REF> [--data-dir <path>]
      mix vct.workspace reorder <name-or-point> <id,id,...> [--data-dir <path>]
      mix vct.workspace delete <name-or-point> [--data-dir <path>]\
    """
  end

  ## Command line parsing

  defp command!([]), do: Mix.raise("Missing subcommand.\n\n#{usage()}")

  defp command!([subcommand | rest]) do
    case Map.fetch(@commands, subcommand) do
      {:ok, {arity, tag}} -> to_command(tag, subcommand, rest, arity)
      :error -> Mix.raise("Unknown subcommand #{inspect(subcommand)}.\n\n#{usage()}")
    end
  end

  defp to_command(tag, _subcommand, rest, arity) when length(rest) == arity,
    do: List.to_tuple([tag | rest])

  defp to_command(_tag, subcommand, rest, arity) when length(rest) < arity do
    Mix.raise(
      "Missing argument(s) for `#{subcommand}`: expected #{@arguments[subcommand]}.\n\n" <>
        usage()
    )
  end

  defp to_command(_tag, subcommand, rest, arity) do
    Mix.raise(
      "Unexpected argument(s) for `#{subcommand}`: #{inspect(Enum.drop(rest, arity))}\n\n" <>
        usage()
    )
  end

  defp build_spec!({:list}, opts) do
    reject_create_options!("list", opts)
    %{kind: :list}
  end

  defp build_spec!({:show, key}, _opts), do: %{kind: :show, key: key!(key)}

  defp build_spec!({:create, name}, opts) do
    %{
      kind: :create,
      name: name!(name),
      description: Keyword.get(opts, :description),
      slug: slug!(Keyword.get(opts, :slug)),
      members: members!(Keyword.get_values(opts, :member))
    }
  end

  defp build_spec!({:rename, key, new_name}, opts) do
    reject_create_options!("rename", opts)
    %{kind: :rename, key: key!(key), name: name!(new_name)}
  end

  defp build_spec!({:set_slug, key, new_slug}, opts) do
    reject_create_options!("set-slug", opts)
    %{kind: :set_slug, key: key!(key), slug: slug!(new_slug)}
  end

  defp build_spec!({:add_member, key, ref}, opts) do
    reject_create_options!("add-member", opts)
    %{kind: :add_member, key: key!(key), ref: member_ref!(ref)}
  end

  defp build_spec!({:remove_member, key, selector}, opts) do
    reject_create_options!("remove-member", opts)
    %{kind: :remove_member, key: key!(key), selector: selector!(selector)}
  end

  defp build_spec!({:reorder, key, ids}, opts) do
    reject_create_options!("reorder", opts)
    %{kind: :reorder, key: key!(key), ids: ids!(ids)}
  end

  defp build_spec!({:delete, key}, opts) do
    reject_create_options!("delete", opts)
    %{kind: :delete, key: key!(key)}
  end

  ## Argument validation (all of it runs BEFORE the store boots)

  # `--member` / `--description` / `--slug` belong to `create` alone.
  defp reject_create_options!(subcommand, opts) do
    present = [
      {"member", Keyword.get_values(opts, :member) != []},
      {"description", Keyword.get(opts, :description) != nil},
      {"slug", Keyword.get(opts, :slug) != nil}
    ]

    Enum.each(present, fn {switch, present?} ->
      if present? do
        Mix.raise(
          "`--#{switch}` is only valid with `create` (got it for `#{subcommand}`).\n\n" <>
            usage()
        )
      end
    end)
  end

  defp key!(value) do
    case String.trim(value) do
      "" ->
        Mix.raise("`<name-or-point>` must not be blank (got #{inspect(value)}).\n\n#{usage()}")

      key ->
        key
    end
  end

  defp name!(value) do
    case String.trim(value) do
      "" -> Mix.raise("The workspace name must be a non-blank string (got #{inspect(value)}).")
      name -> name
    end
  end

  defp slug!(nil), do: nil

  defp slug!(value) do
    case String.trim(value) do
      "" ->
        Mix.raise("`--slug` must not be blank; omit it to derive the slug from the name.")

      slug ->
        if VctPath.valid_segment?(slug) do
          slug
        else
          Mix.raise(
            "Invalid --slug #{inspect(value)}: a slug is ONE vct:/// path segment " <>
              "(no separator, and not `.` or `..`)."
          )
        end
    end
  end

  defp members!([]) do
    Mix.raise("`create` needs at least one --member <POINT_OR_PATH>.\n\n#{usage()}")
  end

  defp members!(raw_members), do: Enum.map(raw_members, &member_ref!/1)

  defp member_ref!(value) do
    case String.trim(value) do
      "" ->
        Mix.raise("Empty member value; pass a vct:/// point or an OS path.")

      "vct:" <> _rest = point ->
        point_ref!(point)

      path ->
        %{"path" => expand_path(path)}
    end
  end

  # A member point is validated (and refused when it names a workspace) BEFORE
  # the store boots, so a mistyped or nested ref never touches a database.
  defp point_ref!(point) do
    if VCT.workspace_point?(point) do
      Mix.raise("a workspace cannot be a member (workspaces never nest): #{point}")
    end

    case VctPath.parse(point) do
      {:ok, _parsed} -> %{"point" => point}
      {:error, reason} -> Mix.raise("Invalid member point #{inspect(point)}: #{inspect(reason)}")
    end
  end

  defp selector!(value) do
    case String.trim(value) do
      "" ->
        Mix.raise("Empty <MEMBER_ID_OR_REF>; pass a member id, a vct:/// point or an OS path.")

      selector ->
        # An id or a point is passed verbatim; only a path-shaped selector is
        # expanded (`~` and relative forms), so `app-a` never becomes a path.
        if path_selector?(selector), do: expand_path(selector), else: selector
    end
  end

  defp path_selector?("~" <> _rest), do: true
  defp path_selector?(selector), do: EvoGit.Platform.absolute_path?(selector)

  defp ids!(value) do
    ids = value |> String.split(",") |> Enum.map(&String.trim/1)

    if Enum.any?(ids, &(&1 == "")) do
      Mix.raise(
        "`reorder` needs a comma-separated <id,id,...> list with no empty entries " <>
          "(got #{inspect(value)}).\n\n" <> usage()
      )
    end

    ids
  end

  defp data_dir(opts) do
    opts
    |> Keyword.get(
      :data_dir,
      Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())
    )
    |> expand_path()
  end

  defp expand_path("~"), do: home_dir()

  defp expand_path("~" <> <<separator, rest::binary>>) when separator in [?/, ?\\],
    do: Path.expand(rest, home_dir())

  defp expand_path(path), do: Path.expand(path)

  defp home_dir do
    System.user_home() || Mix.raise("Cannot expand `~`: the home directory is unknown.")
  end

  ## Subcommands

  defp execute(%{kind: :list}, _data_dir) do
    case VCT.workspace_entries() do
      [] ->
        shell().info("No workspaces.")

      entries ->
        shell().info("Workspaces: #{length(entries)}")
        print_entries(entries)
    end
  end

  defp execute(%{kind: :show, key: key}, data_dir) do
    key |> fetch_entry!(data_dir) |> print_entry()
  end

  defp execute(%{kind: :create} = spec, data_dir) do
    opts = if spec.slug, do: [slug: spec.slug], else: []

    case VCT.create_workspace(spec.name, spec.description, spec.members, opts) do
      {:ok, %Link{point: point}} ->
        point |> fetch_entry!(data_dir) |> print_entry()

      {:error, reason} ->
        fail("create", spec.name, data_dir, reason)
    end
  end

  defp execute(%{kind: :rename} = spec, data_dir) do
    spec.key
    |> VCT.rename_workspace(spec.name)
    |> print_mutation("rename", spec.key, data_dir)
  end

  defp execute(%{kind: :set_slug} = spec, data_dir) do
    spec.key
    |> VCT.change_workspace_slug(spec.slug)
    |> print_mutation("change the slug of", spec.key, data_dir)
  end

  defp execute(%{kind: :add_member} = spec, data_dir) do
    spec.key
    |> VCT.add_workspace_member(spec.ref)
    |> print_mutation("add a member to", spec.key, data_dir)
  end

  defp execute(%{kind: :remove_member} = spec, data_dir) do
    spec.key
    |> VCT.remove_workspace_member(spec.selector)
    |> print_mutation("remove a member from", spec.key, data_dir)
  end

  defp execute(%{kind: :reorder} = spec, data_dir) do
    spec.key
    |> VCT.reorder_workspace_members(spec.ids)
    |> print_mutation("reorder the members of", spec.key, data_dir)
  end

  defp execute(%{kind: :delete} = spec, data_dir), do: delete_workspace(spec.key, data_dir)

  defp print_mutation(result, action, key, data_dir) do
    case result do
      {:ok, entry} -> print_entry(entry)
      {:error, reason} -> fail(action, key, data_dir, reason)
    end
  end

  # The point is read BEFORE the delete so the confirmation can name it (and an
  # unknown key is reported by the same resolver every other command uses).
  defp delete_workspace(key, data_dir) do
    entry = fetch_entry!(key, data_dir)

    case VCT.delete_workspace(entry.point) do
      :ok -> shell().info("Deleted workspace #{entry.point}")
      {:error, reason} -> fail("delete", key, data_dir, reason)
    end
  end

  defp fetch_entry!(key, data_dir) do
    case VCT.workspace_entries(key, []) do
      {:ok, entry} -> entry
      {:error, reason} -> fail("find", key, data_dir, reason)
    end
  end

  ## Printing

  defp print_entries(entries) do
    entries
    |> Enum.map(&block_lines/1)
    |> Enum.intersperse([""])
    |> List.flatten()
    |> Enum.each(fn line -> shell().info(line) end)
  end

  defp print_entry(entry) do
    entry |> block_lines() |> Enum.each(fn line -> shell().info(line) end)
  end

  defp block_lines(entry) do
    [
      "Workspace: #{value_or(entry.point, "<unknown>")}",
      "  slug: #{value_or(entry.slug, "<unknown>")}",
      "  name: #{value_or(entry.name, "<unknown>")}",
      "  description: #{describe_description(entry.description)}",
      "  point: #{value_or(entry.point, "<unknown>")}",
      "  physical path: #{describe_physical_path(entry.path)}"
    ] ++ member_lines(entry)
  end

  defp member_lines(entry) do
    members = Map.get(entry, :members) || []
    missing = Map.get(entry, :missing) || []
    nested = Map.get(entry, :nested) || []

    if members == [] and missing == [] and nested == [] do
      ["  members: (none)"]
    else
      ["  members (resolved, stored order):"] ++
        Enum.map(members, &member_line/1) ++
        Enum.map(missing, &ref_line("MISSING", &1)) ++
        Enum.map(nested, &ref_line("NESTED", &1))
    end
  end

  defp member_line(member) do
    "    id: #{value_or(member.id, "<none>")} | role: #{value_or(member.role, "<none>")} | " <>
      "path: #{value_or(member.path, "<none>")} | point: #{value_or(member.point, "<none>")}"
  end

  defp ref_line(kind, ref), do: "    #{kind}: #{ref_label(ref)} (id: #{ref_id(ref)})"

  defp describe_description(description) when description in [nil, ""], do: "(none)"
  defp describe_description(description) when is_binary(description), do: description
  defp describe_description(description), do: inspect(description)

  # The materialized path inside the VCT root; an entry that cannot compute one
  # prints a placeholder instead of failing the whole block.
  defp describe_physical_path(path), do: value_or(path, "<unavailable>")

  defp value_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp value_or(_value, fallback), do: fallback

  defp ref_id(ref) when is_map(ref) do
    ref |> Map.get("id", Map.get(ref, :id)) |> value_or("<unknown>")
  end

  defp ref_id(_ref), do: "<unknown>"

  # A STORED member ref as one readable token: the point when it has one (the
  # resolution rule is point-first), else the OS path.
  defp ref_label(%{"point" => point, "path" => nil}) when is_binary(point), do: point
  defp ref_label(%{"point" => nil, "path" => path}) when is_binary(path), do: path

  defp ref_label(%{"point" => point, "path" => path}) when is_binary(point),
    do: "#{point} (#{path})"

  defp ref_label(other), do: inspect(other)

  ## Isolated stack

  # One throw-away supervisor per run: an isolated PubSub, ONE uniquely-named
  # single-connection `EvoGit.Store` on the target database (it creates the
  # directory and auto-migrates) and ONE uniquely-named `EvoGit.VCT` bound to
  # that store. The VCT client calls resolve their target through the
  # `:evogit_vct_server` process-dictionary seam, so this process is pointed at
  # the private instance for the duration of the command.
  defp with_stack(data_dir, fun) do
    db_path = db_path(data_dir)

    Enum.each(@runtime_apps, &ensure_runtime_app!/1)

    unique = System.unique_integer([:positive])
    store = :"vct_workspace_task_store_#{unique}"
    vct = :"vct_workspace_task_vct_#{unique}"
    pubsub = :"vct_workspace_task_pubsub_#{unique}"

    children = [
      {Phoenix.PubSub, name: pubsub},
      Supervisor.child_spec({EvoGit.Store, data_dir: db_path, name: store, pool_size: 1},
        id: store
      ),
      Supervisor.child_spec(
        {EvoGit.VCT, name: vct, data_dir: data_dir, store: store, pubsub: pubsub},
        id: vct
      )
    ]

    case Supervisor.start_link(children, strategy: :one_for_one) do
      {:ok, supervisor} ->
        previous = Process.put(:evogit_vct_server, vct)

        try do
          fun.()
        after
          Process.put(:evogit_vct_server, previous)
          stop_stack(supervisor)
        end

      {:error, reason} ->
        Mix.raise("Failed to start the task-store stack on #{db_path}: #{inspect(reason)}")
    end
  end

  defp ensure_runtime_app!(app) do
    case Application.ensure_all_started(app) do
      {:ok, _started} -> :ok
      {:error, reason} -> Mix.raise("Could not start #{inspect(app)}: #{inspect(reason)}")
    end
  end

  # The stack is best-effort teardown: a command that already raised must keep
  # its ORIGINAL error, so a dead/never-started supervisor is not an error.
  defp stop_stack(supervisor) do
    Supervisor.stop(supervisor)
  catch
    :exit, _reason -> :ok
  end

  defp db_path(data_dir), do: Path.join(data_dir, "tasks.sqlite")

  ## Error messages

  # The REAL reason always reaches the operator: a human sentence for the atoms
  # `EvoGit.VCT` documents, plus `inspect/1` of the raw value.
  defp fail(action, subject, data_dir, reason) do
    Mix.raise(
      "Could not #{action} workspace #{inspect(subject)} in #{db_path(data_dir)}: " <>
        "#{describe_error(reason)} (#{inspect(reason)})"
    )
  end

  defp describe_error(:no_members), do: "a workspace needs at least one member"
  defp describe_error(:invalid_slug), do: "the slug must be one valid vct:/// segment"
  defp describe_error(:slug_taken), do: "another link already owns that slug"

  defp describe_error({:member_is_workspace, point}),
    do: "a workspace cannot be a member (workspaces never nest): #{point}"

  defp describe_error({:invalid_member, ref}),
    do: "invalid member ref (needs a vct:/// point and/or an absolute OS path): #{inspect(ref)}"

  defp describe_error(:invalid_members), do: "members must be a list of member refs"
  defp describe_error(:invalid_name), do: "the workspace name must be a non-blank string"
  defp describe_error(:member_exists), do: "that repository is already a member"
  defp describe_error(:member_not_found), do: "no member matches that id, point or path"
  defp describe_error(:last_member), do: "a workspace must keep at least one member"

  defp describe_error(:invalid_member_order),
    do: "the new order must list EVERY current member id exactly once"

  defp describe_error(:not_found), do: "no workspace row with that point or name exists"

  defp describe_error(:not_a_workspace),
    do:
      "that key resolves to a link that is NOT a workspace " <>
        "(workspaces are vct:///workspaces/<slug>)"

  defp describe_error(:invalid_point),
    do: "that key is neither a vct:///workspaces/<slug> point nor a bare workspace name"

  defp describe_error(:vct_unavailable), do: "the VCT server is unavailable"
  defp describe_error(_other), do: "unexpected error"

  defp shell, do: Mix.shell()
end
