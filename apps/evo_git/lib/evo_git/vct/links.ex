defmodule EvoGit.VCT.Links do
  @moduledoc """
  Internal link-TABLE helpers for `EvoGit.VCT`.

  This module is an internal helper of `EvoGit.VCT` and owns every operation
  that works on the in-memory LINK LIST plus the store: boot loading, the
  `:system_links` merge, OS-path and name validation, listing/search/limit,
  point and path resolution, removal and the whole-table persist.
  The pure LIST rules stay in `EvoGit.VCT.Table` — nothing here re-implements
  them — and the link value object stays in `EvoGit.VCT.Link`.

  `persist/3` replaces the WHOLE table atomically
  (`EvoGit.Store.save_vct_links/2`) and `commit/4` is the ONE mutation funnel:
  it persists, then replaces the cached list, then broadcasts exactly one
  `{:vct_updated, node()}` on `"vct"`.
  A failed persist answers `{:error, :store_unavailable}` (or the store's own
  reason) and leaves both memory and the database untouched.

  A boot that could not READ the table is UNKNOWN, never empty: `load_table/1`
  reports the failure separately from an empty table, the decoded rows plus the
  raw undecodable ones ride `EvoGit.VCT`'s state, and every persist writes the
  preserved rows back VERBATIM — an unreadable row (or a failed read) can never
  delete a link.
  """

  require Logger

  alias EvoGit.VCT.Call
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Materialize
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.Workspaces
  alias EvoGit.VCT.Path, as: VctPath

  @default_max_projects 100

  @doc false
  @spec max_projects() :: pos_integer()
  def max_projects do
    case Application.get_env(:evo_git, :vct_max_projects) do
      value when is_integer(value) and value > 0 -> value
      _other -> @default_max_projects
    end
  end

  ## Boot: load the link table from the task store

  # Reads the table ONCE and splits it into the decoded links plus the RAW
  # STRING-KEYED store maps that could not be decoded, which the caller carries
  # and hands back to `persist/3` so an unreadable row is preserved instead of
  # dropped. A FAILED READ is reported as `{:error, reason}` — never as an empty
  # table — so boot never confuses "no links" with "unknown".
  @doc false
  @spec load_table(term()) :: {:ok, [Link.t()], [map()]} | {:error, term()}
  def load_table(store) do
    case read_store_rows(store) do
      {:ok, rows} when is_list(rows) -> split_rows(rows)
      {:ok, other} -> {:error, {:invalid_store_reply, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp split_rows(rows) do
    {links, preserved} =
      Enum.reduce(rows, {[], []}, fn row, {links, preserved} ->
        case Link.from_map(row) do
          {:ok, link} ->
            {[link | links], preserved}

          {:error, reason} ->
            Logger.warning("VCT: preserving an undecodable link row: #{inspect({row, reason})}")
            {links, [row | preserved]}
        end
      end)

    {:ok, Enum.reverse(links), Enum.reverse(preserved)}
  end

  # Total: a store that is absent, down or timed out never crashes boot — the
  # failure is logged ONCE here and reported as `{:error, :store_unavailable}`.
  defp read_store_rows(store) do
    {:ok, EvoGit.Store.list_vct_links(store)}
  rescue
    exception ->
      Logger.warning("VCT: could not load the link table: #{Exception.message(exception)}")
      {:error, :store_unavailable}
  catch
    :exit, reason ->
      Logger.warning("VCT: could not load the link table: #{inspect(reason)}")
      {:error, :store_unavailable}
  end

  ## Boot: host-declared system links

  @doc false
  @spec merge_system_links([Link.t()], term()) :: {[Link.t()], boolean()}
  def merge_system_links(links, entries) when is_list(entries) do
    # Folds the `:system_links` entries through `Table.ensure_link/4` IN ORDER,
    # so booting over an already-correct table changes nothing (no write, no
    # broadcast). A malformed entry is skipped with a warning: boot never fails
    # on host-provided metadata.
    Enum.reduce(entries, {links, false}, fn entry, {acc, changed?} ->
      case system_link(entry) do
        {:ok, point, path, name} ->
          fold_system_link(acc, changed?, entry, point, path, name)

        :error ->
          warn_skipped_system_link(entry, :invalid_entry)
          {acc, changed?}
      end
    end)
  end

  def merge_system_links(links, _entries), do: {links, false}

  defp fold_system_link(acc, changed?, entry, point, path, name) do
    case project_path_owner(acc, point, path) do
      nil ->
        case Table.ensure_link(acc, point, path, name) do
          {:ok, ensured, _link, entry_changed?} ->
            {ensured, changed? or entry_changed?}

          {:error, reason} ->
            warn_skipped_system_link(entry, reason)
            {acc, changed?}
        end

      %Link{point: owner} ->
        # A system link must never take over an OS path a user registered as a
        # PROJECT: `ensure_link/4`'s MOVE rule would carry that row onto the
        # reserved point and `projects/1` would silently stop listing the
        # project. The project row stays untouched and the entry's own point
        # keeps whatever it holds today (possibly nothing) — expected host
        # state, so this is informational, never a warning.
        Logger.info(
          "VCT: not taking over the OS path #{path} for system link #{point}: " <>
            "it belongs to the project link #{owner}"
        )

        {acc, changed?}
    end
  end

  # A path owned by a PROJECT link at a DIFFERENT point is that user's link,
  # not a system link's to take. A reserved→reserved move stays allowed (a
  # system link may be re-pointed between reserved points), and the entry's OWN
  # point is always folded through `ensure_link/4` (an idempotent no-op).
  defp project_path_owner(links, point, path) do
    case Table.find_by_os_path(links, Table.normalize_os_path(path)) do
      %Link{point: ^point} -> nil
      %Link{point: owner} = link -> if Table.reserved?(owner), do: nil, else: link
      nil -> nil
    end
  end

  defp warn_skipped_system_link(entry, reason) do
    Logger.warning("VCT: skipping a malformed system link: #{inspect({entry, reason})}")
  end

  defp system_link(entry) when is_list(entry) or is_map(entry) do
    with point when is_binary(point) <- fetch_entry(entry, :point),
         {:ok, canonical} <- VctPath.canonical(point),
         path when is_binary(path) <- fetch_entry(entry, :path),
         {:ok, name} <- system_link_name(fetch_entry(entry, :name)) do
      {:ok, canonical, path, name}
    else
      _reason -> :error
    end
  end

  defp system_link(_entry), do: :error

  defp system_link_name(nil), do: {:ok, nil}
  defp system_link_name(name) when is_binary(name), do: {:ok, Table.normalize_name(name)}
  defp system_link_name(_name), do: :error

  defp fetch_entry(entry, key) when is_map(entry),
    do: Map.get(entry, key) || Map.get(entry, Atom.to_string(key))

  defp fetch_entry(entry, key) when is_list(entry), do: Keyword.get(entry, key)

  ## Mutations

  @doc false
  @spec handle_link(map(), term(), keyword()) :: {:reply, term(), map()}
  def handle_link(state, path, opts) do
    with {:ok, os_path} <- validate_os_path(path),
         {:ok, name} <- extract_name(opts) do
      {:ok, registered, link} = Table.register(state.links, os_path, name, DateTime.utc_now())
      links = Table.enforce_cap(registered, max_projects())

      # The cap may have evicted project links: the enforced list is a
      # suffix-filtered copy of `registered`, so `registered -- links` is
      # exactly the dropped rows (struct value equality). Materialize the new
      # link and forget each evicted object best effort.
      evicted = registered -- links
      ops = [{:materialize, link} | Enum.map(evicted, &{:forget, &1})]

      commit(state, links, {:ok, link}, ops)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc false
  @spec handle_ensure_link(map(), term(), term(), keyword()) :: {:reply, term(), map()}
  def handle_ensure_link(state, point, path, opts) do
    with {:ok, canonical} <- VctPath.canonical(point),
         {:ok, os_path} <- validate_os_path(path),
         {:ok, name} <- extract_name(opts),
         {:ok, ensured, link, changed?} <-
           Table.ensure_link(state.links, canonical, os_path, name) do
      links = Table.enforce_cap(ensured, max_projects())

      if changed? do
        commit(state, links, {:ok, link}, [{:materialize, link}])
      else
        # Nothing to write: no persist, no broadcast, no timestamp churn. Still
        # repair the materialized tree best effort, so a no-op ensure never
        # leaves a missing object behind.
        Materialize.materialize(link, state.vct_dir, state.links)
        {:reply, {:ok, link}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc false
  @spec handle_forget(map(), term()) :: {:reply, term(), map()}
  def handle_forget(state, key) do
    case remove_from(state.links, key) do
      {:ok, links, removed} -> commit(state, links, :ok, [{:forget, removed}])
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The ONE mutation funnel: persist the WHOLE table, then replace the cache,
  # then broadcast ONCE, then apply the materialization ops best effort.
  # `ok_reply` is what the caller gets on success; a materialization failure
  # never changes that reply.
  #
  # A boot that could not READ the table (`loaded?: false`) makes every mutation
  # `{:error, :store_unavailable}`: persisting the CACHE then would write an
  # empty table over rows we never read.
  @doc false
  @spec commit(map(), [Link.t()], term(), [term()]) :: {:reply, term(), map()}
  def commit(state, links, ok_reply, ops \\ []) do
    if loaded?(state) do
      case persist(state.store, links, preserved_rows(state)) do
        :ok ->
          broadcast_link_change(state.pubsub)
          apply_ops(ops, state, links)
          {:reply, ok_reply, %{state | links: links}}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :store_unavailable}, state}
    end
  end

  # `loaded?: false` means boot could not READ the table, so it is UNKNOWN — not
  # empty. An absent key (a state assembled by a test) reads as loaded.
  defp loaded?(state), do: Map.get(state, :loaded?, true) != false

  defp preserved_rows(state), do: Map.get(state, :preserved, [])

  # Materialization runs ONLY after a SUCCESSFUL persist AND the single
  # broadcast — the persisted row stays authoritative, so a persist failure
  # materializes nothing. Ops are applied with the NEW link list (a workspace's
  # member symlinks need the resolved table).
  defp apply_ops(ops, state, links) do
    Enum.each(ops, fn
      {:materialize, %Link{} = link} -> Materialize.materialize(link, state.vct_dir, links)
      {:forget, link_or_point} -> Materialize.forget_link(link_or_point, state.vct_dir)
      {:delete_workspace, point} -> Materialize.delete_workspace(point, state.vct_dir)
      _other -> :ok
    end)
  end

  # The WHOLE table is replaced atomically by the store, so the in-memory list
  # and the database can never disagree; a failed write leaves both untouched.
  #
  # `preserved` carries the RAW store rows the decoder could not understand:
  # they are appended VERBATIM, so a malformed row survives every persist. A
  # decoded link always WINS a point it now owns, so the two shapes can never
  # collide on the `point` unique key. The store round-trips the 7 columns of an
  # entry map unchanged (an untranslatable value raises inside the transaction
  # and leaves the table untouched, never dropping rows).
  @doc false
  @spec persist(term(), [Link.t()], [map()]) :: :ok | {:error, term()}
  def persist(store, links, preserved \\ []) do
    EvoGit.Store.save_vct_links(
      store,
      Enum.map(links, &Link.to_map/1) ++ preserved(preserved, links)
    )
  rescue
    exception ->
      Logger.warning("VCT: could not persist the link table: #{Exception.message(exception)}")
      {:error, :store_unavailable}
  catch
    :exit, reason ->
      Logger.warning("VCT: could not persist the link table: #{inspect(reason)}")
      {:error, :store_unavailable}
  end

  # The preserved rows worth writing: still a map, one per point, and never a
  # point a DECODED link already owns (the decoded spelling wins).
  defp preserved(preserved, links) when is_list(preserved) do
    owned = link_points(links)

    preserved
    |> Enum.filter(&is_map/1)
    |> Enum.uniq_by(&raw_point/1)
    |> Enum.reject(fn row -> MapSet.member?(owned, raw_point(row)) end)
  end

  defp preserved(_preserved, _links), do: []

  defp link_points(links) do
    Enum.reduce(links, MapSet.new(), fn
      %Link{point: point}, acc -> MapSet.put(acc, point)
      _other, acc -> acc
    end)
  end

  defp raw_point(row) when is_map(row), do: Map.get(row, "point") || Map.get(row, :point)
  defp raw_point(_row), do: nil

  # ONE broadcast per successful mutation: the node-aware `"vct"` notification,
  # published on the instance's own PubSub (`:pubsub` init opt).
  @doc false
  @spec broadcast_link_change(term()) :: :ok
  def broadcast_link_change(pubsub),
    do: Call.broadcast(pubsub, "vct", {:vct_updated, node()})

  ## Reads

  @doc false
  @spec list([Link.t()], keyword()) :: [Link.t()]
  def list(links, opts) do
    links
    |> listed_links(opts)
    |> Table.sort_by_recency()
    |> apply_limit(Keyword.get(opts, :limit))
  end

  @doc false
  @spec search([Link.t()], term(), keyword()) :: [Link.t()]
  def search(links, query, opts) do
    links
    |> listed_links(opts)
    |> matching_links(query)
    |> Table.sort_by_recency()
    |> apply_limit(Keyword.get(opts, :limit))
  end

  @doc false
  @spec apply_limit([Link.t()], term()) :: [Link.t()]
  def apply_limit(links, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(links, limit)

  def apply_limit(links, _limit), do: links

  # Project links only, or project + workspace links when the caller opts in.
  defp listed_links(links, opts) do
    if include_workspaces?(opts),
      do: Table.project_links(links) ++ Table.workspace_links(links),
      else: Table.project_links(links)
  end

  defp include_workspaces?(opts), do: Keyword.get(opts, :include_workspaces, false) == true

  # Case-insensitive substring match over name, OS path and VCT point.
  defp matching_links(links, query) when is_binary(query) do
    needle = query |> String.trim() |> String.downcase()

    if needle == "" do
      links
    else
      Enum.filter(links, fn link ->
        Enum.any?([link.name, link.path, link.point], &contains?(&1, needle))
      end)
    end
  end

  defp matching_links(_links, _query), do: []

  defp contains?(value, needle) when is_binary(value),
    do: String.contains?(String.downcase(value), needle)

  defp contains?(_value, _needle), do: false

  ## Point / path resolution

  @doc false
  @spec resolve([Link.t()], term()) ::
          {:ok, Link.t()} | {:error, :not_found | :invalid_point}
  def resolve(links, %VctPath{} = point), do: resolve_point(links, VctPath.format(point))

  def resolve(links, key) when is_binary(key) do
    if point_string?(key) do
      case VctPath.parse(key) do
        {:ok, point} -> resolve_point(links, VctPath.format(point))
        {:error, _reason} -> {:error, :invalid_point}
      end
    else
      case Table.find_by_os_path(links, key) do
        nil -> {:error, :not_found}
        link -> {:ok, link}
      end
    end
  end

  def resolve(_links, _other), do: {:error, :not_found}

  defp resolve_point(links, point) do
    case Table.find_by_point(links, point) do
      nil -> {:error, :not_found}
      link -> {:ok, link}
    end
  end

  # The OS path a project/reserved link points at: a workspace owns no OS path
  # (`:not_a_link`), and a resolved link without a binary path is `:not_found`.
  # `resolve/2`'s own errors (`:not_found` / `:invalid_point`) pass through.
  @doc false
  @spec link_target([Link.t()], term()) ::
          {:ok, String.t()} | {:error, :not_a_link | :not_found | :invalid_point}
  def link_target(links, key) do
    case resolve(links, key) do
      {:ok, %Link{} = link} ->
        cond do
          Link.workspace?(link) -> {:error, :not_a_link}
          is_binary(link.path) -> {:ok, link.path}
          true -> {:error, :not_found}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec link_for_path([Link.t()], term()) :: Link.t() | nil
  def link_for_path(links, os_path), do: Table.link_for_path(links, os_path)

  # The ONE VCT-path derivation pass: the containing link is resolved for
  # `repo_root` ONCE and every relative path is then mapped through the pure
  # `Table.vct_path_for/2`.
  @doc false
  @spec vct_paths([Link.t()], term(), [String.t()]) :: [String.t() | nil]
  def vct_paths(links, repo_root, relative_paths) do
    link = Table.link_for_path(links, repo_root)
    Enum.map(relative_paths, fn relative_path -> Table.vct_path_for(link, relative_path) end)
  end

  ## Removal

  # A RESERVED (system) link can never be forgotten — neither by its point
  # (whether or not a row exists) nor by its OS path.
  @doc false
  @spec remove_from([Link.t()], term()) :: {:ok, [Link.t()], Link.t()} | {:error, term()}
  def remove_from(links, %VctPath{} = point),
    do: refuse_reserved_or_remove_by_point(links, VctPath.format(point))

  def remove_from(links, key) when is_binary(key) do
    if point_string?(key) do
      case VctPath.parse(key) do
        {:ok, point} -> refuse_reserved_or_remove_by_point(links, VctPath.format(point))
        {:error, _reason} -> {:error, :invalid_point}
      end
    else
      # An OS path first (a workspace owns none), then a BARE WORKSPACE NAME.
      case refuse_reserved_or_remove_by_path(links, key) do
        {:error, :not_found} -> Workspaces.forget_by_name(links, key)
        other -> other
      end
    end
  end

  def remove_from(_links, _key), do: {:error, :not_found}

  defp refuse_reserved_or_remove_by_point(links, point) do
    if Table.reserved?(point),
      do: {:error, :reserved_point},
      else: Table.remove_by_point(links, point)
  end

  defp refuse_reserved_or_remove_by_path(links, os_path) do
    case Table.find_by_os_path(links, os_path) do
      nil ->
        {:error, :not_found}

      link ->
        if Table.reserved?(link.point),
          do: {:error, :reserved_point},
          else: Table.remove_by_path(links, os_path)
    end
  end

  ## Input handling

  @doc false
  @spec point_string?(term()) :: boolean()
  def point_string?(value) when is_binary(value), do: String.starts_with?(value, "vct:")
  def point_string?(_value), do: false

  @doc false
  @spec validate_os_path(term()) ::
          {:ok, String.t()} | {:error, :invalid_path | :relative_path}
  def validate_os_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" -> {:error, :invalid_path}
      not EvoGit.Platform.absolute_path?(trimmed) -> {:error, :relative_path}
      true -> {:ok, trimmed}
    end
  end

  def validate_os_path(_path), do: {:error, :invalid_path}

  @doc false
  @spec extract_name(term()) :: {:ok, String.t() | nil} | {:error, {:invalid_name, term()}}
  def extract_name(opts) when is_list(opts) do
    case Keyword.get(opts, :name) do
      nil -> {:ok, nil}
      name when is_binary(name) -> {:ok, Table.normalize_name(name)}
      other -> {:error, {:invalid_name, other}}
    end
  end

  def extract_name(other), do: {:error, {:invalid_name, other}}
end
