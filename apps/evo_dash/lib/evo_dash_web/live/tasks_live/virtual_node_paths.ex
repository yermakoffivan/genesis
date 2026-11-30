defmodule EvoDashWeb.TasksLive.VirtualNodePaths do
  @moduledoc """
  Physical-path cache for the VCT VIRTUAL-NODE tasks of the Tasks page.

  A task started on a workspace point (`vct:///workspaces/<slug>`) executes in
  the VCT tree and owns no git repository — no branch, no worktree, no `repos`.
  Its card can only be honest about WHERE it ran by showing the point's
  PHYSICAL OS path, which lives in the core
  (`EvoGit.VCT.physical_path/1`). That lookup is resolved OFF-PROCESS after a
  page load lands and cached here, one entry per point:

      %{point => %{state: :loading | :ok | :error, path: binary | nil,
                   seq: pos_integer, node: node()}}

  The cache is keyed by the point ALONE (a point fully identifies its path);
  each entry also carries the `node` it was requested on, so a remote node's
  path can never leak into a local view — the page clears the whole cache on a
  node switch (`reset/0`).

  ## Staleness guards

  Every spawned lookup takes a monotonic `seq` from the page's
  `:virtual_node_path_seq` assign (bumped once per spawned request).
  `apply_result/5` applies a result ONLY when the entry it names still exists
  with the SAME `seq` AND the reported node is the page's current node; a
  superseded or foreign-node result is dropped. A lookup the supervisor refuses
  to start (`EvoDash.SafeCall.start/3` answers `{:error, reason}` and sends
  nothing) settles the entry as `:error` immediately, so a card can never sit
  in a permanent loading state.

  No polling, no timers, no PubSub: entries are seeded by a landed page load
  (`maybe_start/2`) and settled by the tagged async result
  (`{:virtual_node_path, point, seq, node}`). A failed entry is NOT retried
  until the page's next node switch.

  `handle_result/2` is the LiveView-side continuation of that tagged result: it
  applies the same guards and then re-emits the stream rows that point answers,
  because a stream row is NOT re-rendered by a plain assign change.
  """
  import Phoenix.LiveView, only: [stream_insert: 3]

  alias EvoDashWeb.VirtualNodeFacts

  @typedoc """
  One point's cache entry. `state: :ok` is the only state whose `path` is
  rendered; `:loading` and `:error` both render nothing.
  """
  @type entry :: %{
          state: :loading | :ok | :error,
          path: String.t() | nil,
          seq: pos_integer(),
          node: node() | nil
        }

  @type cache :: %{optional(String.t()) => entry()}

  @doc "The empty cache — the page's node-switch reset."
  @spec reset() :: cache()
  def reset, do: %{}

  @doc """
  The binary physical path of `point`, or `nil` while it is loading, after a
  failure, or for an unknown point. The single reader used by the card.
  """
  @spec path(term(), term()) :: String.t() | nil
  def path(cache, point) when is_map(cache) and is_binary(point) do
    case Map.get(cache, point) do
      %{state: :ok, path: path} -> nonblank(path)
      _ -> nil
    end
  end

  def path(_cache, _point), do: nil

  @doc """
  Seeds one `:loading` entry per DISTINCT virtual-node point of `tasks` and
  starts its off-process physical-path lookup. A point already present in the
  cache is skipped (loaded, loading or failed — an error is not retried here),
  and non-virtual / point-less / garbage rows contribute nothing.
  """
  @spec maybe_start(map(), term()) :: map()
  def maybe_start(socket, tasks), do: Enum.reduce(points(tasks), socket, &start(&2, &1))

  @doc """
  Applies an async lookup result, guarded by point + seq + node. Anything that
  does not name the current, still-awaited entry is dropped.
  """
  @spec apply_result(map(), term(), term(), term(), term()) :: map()
  def apply_result(socket, point, seq, node, result) do
    case cached_entry(socket, point) do
      %{seq: entry_seq, node: entry_node} = entry
      when entry_seq == seq and entry_node == node ->
        if Map.get(assigns(socket), :current_node) == node do
          put_assign(
            socket,
            :virtual_node_paths,
            Map.put(cache(socket), point, Map.merge(entry, normalize(result)))
          )
        else
          socket
        end

      _ ->
        socket
    end
  end

  @doc """
  The LiveView continuation of a `{:virtual_node_path, point, seq, node}`
  result: applies it under the point/seq/node guards, then re-emits every
  stream row whose VCT point is `point` so a card whose physical path just
  landed is patched in place (a stream row is not re-rendered when a plain
  assign it reads changes). Inert before the first page load created the stream,
  and a stale/foreign-node result re-emits rows unchanged.
  """
  @spec handle_result(map(), {{:virtual_node_path, term(), term(), term()}, term()}) :: map()
  def handle_result(socket, {{:virtual_node_path, point, seq, node}, result}) do
    socket
    |> apply_result(point, seq, node, result)
    |> refresh_rows(point)
  end

  # --- seeding --------------------------------------------------------------

  defp start(socket, point) do
    cache = cache(socket)

    if Map.has_key?(cache, point) do
      socket
    else
      node = Map.get(assigns(socket), :current_node)
      seq = next_seq(socket)
      entry = %{state: :loading, path: nil, seq: seq, node: node}

      socket =
        socket
        |> put_assign(:virtual_node_path_seq, seq)
        |> put_assign(:virtual_node_paths, Map.put(cache, point, entry))

      case EvoDash.SafeCall.start(self(), {:virtual_node_path, point, seq, node}, fn ->
             EvoDash.NodeContext.call_remote(node, EvoGit.VCT, :physical_path, [point])
           end) do
        {:ok, _pid} ->
          socket

        {:error, _reason} ->
          # Nothing will ever be sent for a child that did not start: settle the
          # entry now instead of leaving it `:loading` forever.
          put_assign(
            socket,
            :virtual_node_paths,
            Map.put(cache(socket), point, %{entry | state: :error})
          )
      end
    end
  end

  defp points(tasks) when is_list(tasks) do
    tasks
    |> Enum.reduce([], fn task, acc -> virtual_point(task, acc) end)
    |> Enum.uniq()
    |> Enum.reverse()
  end

  defp points(_tasks), do: []

  defp virtual_point(task, acc) do
    case VirtualNodeFacts.virtual_node?(task) && VirtualNodeFacts.vct_point(task) do
      point when is_binary(point) -> [point | acc]
      _ -> acc
    end
  end

  defp next_seq(socket) do
    case Map.get(assigns(socket), :virtual_node_path_seq) do
      seq when is_integer(seq) and seq >= 0 -> seq + 1
      _ -> 1
    end
  end

  # --- applying -------------------------------------------------------------

  defp refresh_rows(socket, point) do
    if Map.has_key?(Map.get(assigns(socket), :streams, %{}), :tasks) do
      assigns(socket)
      |> Map.get(:tasks, [])
      |> Enum.filter(&(VirtualNodeFacts.vct_point(&1) == point))
      |> Enum.reduce(socket, fn row, socket -> stream_insert(socket, :tasks, row) end)
    else
      socket
    end
  end

  # A missing / non-map / garbage-named entry means "nothing is awaited here".
  defp cached_entry(socket, point) when is_binary(point) do
    case cache(socket) do
      %{^point => entry} when is_map(entry) -> entry
      _ -> nil
    end
  end

  defp cached_entry(_socket, _point), do: nil

  # Only a usable physical path is `:ok`; every other shape (a core refusal, a
  # transport failure, a non-binary or blank path, garbage) is an honest `:error`
  # that renders nothing.
  defp normalize({:ok, {:ok, path}}) do
    case nonblank(path) do
      nil -> %{state: :error, path: nil}
      path -> %{state: :ok, path: path}
    end
  end

  defp normalize(_result), do: %{state: :error, path: nil}

  # --- assigns --------------------------------------------------------------

  defp cache(socket) do
    case Map.get(assigns(socket), :virtual_node_paths) do
      cache when is_map(cache) -> cache
      _ -> %{}
    end
  end

  # Total read: a caller that is not a socket-shaped map simply has no assigns.
  defp assigns(%{assigns: assigns}) when is_map(assigns), do: assigns
  defp assigns(_socket), do: %{}

  # A real LiveView socket must go through `Phoenix.Component.assign/3` so the
  # change is tracked for the diff renderer; a bare `%{assigns: …}` (unit-test
  # socket) is updated directly.
  defp put_assign(%{assigns: assigns} = socket, key, value) when is_map(assigns) do
    if Map.has_key?(assigns, :__changed__) do
      Phoenix.Component.assign(socket, key, value)
    else
      %{socket | assigns: Map.put(assigns, key, value)}
    end
  end

  defp nonblank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp nonblank(_value), do: nil
end
