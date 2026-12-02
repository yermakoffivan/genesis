defmodule EvoGit.VCT.SlugRepair do
  @moduledoc """
  Internal WORKSPACE SLUG repair for `EvoGit.VCT`.

  A workspace IS its point: `vct:///workspaces/<slug>`, where the slug is the
  point's LAST SEGMENT and therefore the `vct_links.point` PRIMARY KEY. It is
  pinned at creation (from `opts[:slug]` or the display name) and
  `EvoGit.VCT.rename_workspace/2` deliberately changes only the DISPLAY `name`.
  `EvoGit.VCT.Backfill` can mint a workspace from a legacy project link, so a
  row whose slug does not match the repository it groups may exist with no way
  to fix it — this module is that ONE repair path.

  `change_slug/3` is the PURE list transform: it resolves `key` through
  `EvoGit.VCT.Workspaces.resolve/2` (a workspace point, a bare workspace name or
  a `%EvoGit.VCT.Path{}`), validates the requested slug and answers the SAME
  `%EvoGit.VCT.Link{}` with ONLY `point` replaced. Everything else — `name`,
  `description`, `members` (ids, order and the positional `"primary"` role) and
  `last_opened_at` — is preserved BYTE-FOR-BYTE: members are never renumbered or
  re-roled and the name is never re-derived from the new slug.

  ## Ordering: persist the ROW first, then repoint the TASKS

  `handle_change/3` commits the repaired table through the ONE mutation funnel
  (`EvoGit.VCT.Links.commit/4`: persist → ONE `{:vct_updated, node()}` broadcast
  → materialization ops), removing the OLD `<vct_dir>/workspaces/<old_slug>`
  directory and materializing the NEW one in that order. ONLY after a
  SUCCESSFUL commit does it call `EvoGit.Store.relink_workspace_point/2`, which
  rewrites `tasks.linked_workspace_point` plus the `$.vct_point`,
  `$.workspace_point` and `$.workspace.point` JSON keys of persisted tasks.

  That order is the whole point: the link table stays AUTHORITATIVE, so a task
  must never be repointed at a workspace point that does not exist yet. The
  task rewrite is BEST EFFORT — a failure logs ONE warning and never fails the
  reply, because a task pointing at a missing workspace is recoverable (re-run
  the repair) while a rolled-back link row is not.

  A no-op request (the requested slug IS the current one) never persists,
  never broadcasts, never materializes and never churns `last_opened_at`.
  """

  require Logger

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Links
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry
  alias EvoGit.VCT.Workspaces

  @doc false
  @spec change_slug([Link.t()], term(), term()) ::
          {:ok, Link.t(), [Link.t()]} | {:error, term()}
  def change_slug(links, key, new_slug) do
    with {:ok, %Link{} = workspace} <- resolve_workspace(links, key),
         :ok <- require_workspace_point(workspace),
         {:ok, slug} <- require_slug(new_slug) do
      point = workspace_point(slug)

      cond do
        point == workspace.point ->
          # SAME slug: answer the existing row and the UNCHANGED list, so the
          # handler can recognize the no-op without persisting anything.
          {:ok, workspace, links}

        Table.find_by_point(links, point) != nil ->
          {:error, :slug_taken}

        true ->
          renamed = %{workspace | point: point}
          {:ok, renamed, replace_point(links, workspace.point, renamed)}
      end
    end
  end

  @doc false
  @spec handle_change(map(), term(), term()) :: {:reply, term(), map()}
  def handle_change(state, key, new_slug) do
    case change_slug(state.links, key, new_slug) do
      {:ok, %Link{point: new_point} = new_link, new_links} ->
        if new_links == state.links do
          {:reply, {:ok, WorkspaceEntry.entry(state.links, new_link, state.vct_dir)}, state}
        else
          old_point = current_point(state.links, key, new_point)
          entry = WorkspaceEntry.entry(new_links, new_link, state.vct_dir)
          ops = [{:delete_workspace, old_point}, {:materialize, new_link}]

          case Links.commit(state, new_links, {:ok, entry}, ops) do
            {:reply, {:ok, ^entry}, committed} ->
              relink_tasks_best_effort(state.store, old_point, new_point)
              {:reply, {:ok, entry}, committed}

            {:reply, {:error, reason}, _unchanged} ->
              {:reply, {:error, reason}, state}

            other ->
              other
          end
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  ## Resolution

  # An UNKNOWN key and an unusable one (`:invalid_point`) both answer
  # `:not_found`, exactly like `handle_rename/3` answers for a name no row
  # carries: the caller asked for a workspace that does not exist.
  defp resolve_workspace(links, key) do
    case Workspaces.resolve(links, key) do
      {:ok, %{workspace: %Link{} = workspace}} -> {:ok, workspace}
      {:error, reason} when reason in [:not_found, :invalid_point] -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # `Workspaces.resolve/2` already refuses a non-workspace row, so the point
  # check is a belt-and-braces guard; a RESERVED point (a system link outside
  # both namespaces) is never a repairable workspace slug.
  defp require_workspace_point(%Link{} = workspace) do
    cond do
      not Link.workspace?(workspace) -> {:error, :not_a_workspace}
      Table.reserved?(workspace.point) -> {:error, :reserved_point}
      true -> :ok
    end
  end

  # A slug is ONE canonical `vct:///` segment: the sanitizer must be a fixed
  # point (`Table.point_segment/1` folds `/`, `\` and control characters, so a
  # mismatch means the request would be silently rewritten) and the parser must
  # accept it as exactly one segment. Whitespace inside the token is refused
  # too: a slug is a URL-shaped address, and a display name with spaces belongs
  # in `rename_workspace/2`.
  defp require_slug(slug) when is_binary(slug) do
    trimmed = String.trim(slug)

    if valid_slug?(trimmed),
      do: {:ok, trimmed},
      else: {:error, :invalid_slug}
  end

  defp require_slug(_slug), do: {:error, :invalid_slug}

  defp valid_slug?(slug) do
    slug != "" and
      Table.point_segment(slug) == slug and
      VctPath.valid_segment?(slug) and
      not String.match?(slug, ~r/\s/u)
  end

  ## List transform

  defp workspace_point(slug), do: VctPath.format(VctPath.join(VctPath.workspaces(), slug))

  # The row keeps its RELATIVE POSITION: only its `point` changes, so the
  # persisted table order (newest/oldest as the callers computed it) survives.
  defp replace_point(links, old_point, %Link{} = renamed) do
    Enum.map(links, fn
      %Link{point: ^old_point} -> renamed
      link -> link
    end)
  end

  # The point the request started from. `change_slug/3` already proved the key
  # resolves, so the fallback is unreachable; it answers the NEW point so a
  # delete/materialize pair can never target an unrelated row.
  defp current_point(links, key, new_point) do
    case Workspaces.resolve(links, key) do
      {:ok, %{workspace: %Link{point: point}}} -> point
      _other -> new_point
    end
  end

  ## Task repointing (best effort, AFTER the persist)

  defp relink_tasks_best_effort(store, old_point, new_point) do
    case EvoGit.Store.relink_workspace_point(store, old_point, new_point) do
      {:ok, %{linked: linked, rewritten: rewritten}} ->
        Logger.debug(
          "VCT: re-linked #{linked} task row(s) and rewrote #{rewritten} " <>
            "reference(s) from #{old_point} to #{new_point}"
        )

        :ok

      {:error, reason} ->
        Logger.warning(
          "VCT: workspace slug changed from #{old_point} to #{new_point}, " <>
            "but its persisted task references could not be repointed: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    # The store call crosses a process boundary; the link row is already
    # committed and authoritative, so a crashing lookup must never turn a
    # successful repair into an error reply.
    exception ->
      Logger.warning(
        "VCT: workspace slug changed from #{old_point} to #{new_point}, " <>
          "but its persisted task references could not be repointed: " <>
          Exception.message(exception)
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "VCT: workspace slug changed from #{old_point} to #{new_point}, " <>
          "but its persisted task references could not be repointed: #{inspect(reason)}"
      )

      :ok
  end
end
