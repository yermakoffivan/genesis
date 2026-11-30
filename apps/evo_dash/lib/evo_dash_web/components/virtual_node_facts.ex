defmodule EvoDashWeb.VirtualNodeFacts do
  @moduledoc """
  Pure, TOTAL readers for the facts a VCT VIRTUAL-NODE task carries.

  A task started on a workspace point (`vct:///workspaces/<slug>`) executes in
  the VCT tree and owns no git repository: no branch, no worktree, no
  `commit_sha`, `repos: %{}`. Its task opts carry `:virtual_node == true` and
  `:vct_point` (the canonical point); its result may carry
  `result["vct"] = %{"point" => point, "commit_sha" => sha}`, where the sha is
  a commit in the VCT ROOT repository (never a task branch).

  Every reader accepts the shapes the dashboard already hands around — a
  summary map, a `%EvoGit.TaskInfo{}` struct, a decoded opts keyword list, or
  `nil` — and is total: a legacy task without `opts` or without a result reads
  as an ordinary task and renders nothing extra.

  `opts/1` and the two facts are the ONE spelling shared by the task card,
  the tasks page, the review page and the agents page.
  """

  @type result_facts :: %{point: String.t() | nil, commit_sha: String.t() | nil}

  @doc """
  Extracts the opts container from a task summary map, a `%TaskInfo{}` struct,
  a decoded opts keyword list, or an opts map. Returns `nil` for anything else.
  """
  @spec opts(term()) :: keyword() | map() | nil
  def opts(subject) when is_list(subject), do: subject
  def opts(%{opts: opts}) when is_list(opts) or is_map(opts), do: opts
  def opts(%{"opts" => opts}) when is_list(opts) or is_map(opts), do: opts
  def opts(_subject), do: nil

  @doc """
  True only when the persisted opts carry `:virtual_node == true`.
  Total: a nil/unknown subject answers false.
  """
  @spec virtual_node?(term()) :: boolean()
  def virtual_node?(subject), do: fetch_opt(subject, :virtual_node) == true

  @doc """
  The canonical VCT point of a virtual-node (or VCT-point project) task, or
  `nil` when the opts carry no usable binary point.
  """
  @spec vct_point(term()) :: String.t() | nil
  def vct_point(subject) do
    case fetch_opt(subject, :vct_point) do
      point when is_binary(point) and point != "" -> point
      _ -> nil
    end
  end

  @doc """
  The result's `vct` entry as `%{point: point | nil, commit_sha: sha | nil}`,
  or `nil` when the result carries no usable `vct` map.

  Accepts the stored `{:ok, data}` result envelope and a plain result map;
  both atom- and string-keyed maps are read defensively (the `vct` key is not
  in the Store codec's atomized set, so a round-tripped result keeps STRING
  keys). A blank point/commit is normalized to `nil`.
  """
  @spec vct_root_result(term()) :: result_facts() | nil
  def vct_root_result(result) do
    with data when is_map(data) <- unwrap(result),
         vct when is_map(vct) <- Map.get(data, :vct) || Map.get(data, "vct") do
      point = blank_to_nil(Map.get(vct, :point) || Map.get(vct, "point"))
      sha = blank_to_nil(Map.get(vct, :commit_sha) || Map.get(vct, "commit_sha"))

      if point || sha, do: %{point: point, commit_sha: sha}
    else
      _ -> nil
    end
  end

  @doc "The VCT root commit sha carried by a task result, or `nil`."
  @spec vct_root_commit(term()) :: String.t() | nil
  def vct_root_commit(result) do
    case vct_root_result(result) do
      %{commit_sha: sha} -> sha
      nil -> nil
    end
  end

  @doc "The VCT point carried by a task result, or `nil`."
  @spec vct_root_point(term()) :: String.t() | nil
  def vct_root_point(result) do
    case vct_root_result(result) do
      %{point: point} -> point
      nil -> nil
    end
  end

  # Reads one opt by atom or string key from a keyword list or a map.
  defp fetch_opt(subject, key) do
    case opts(subject) do
      opts when is_list(opts) ->
        case List.keyfind(opts, key, 0) do
          {^key, value} -> value
          nil -> keyword_string_value(opts, Atom.to_string(key))
        end

      opts when is_map(opts) ->
        cond do
          Map.has_key?(opts, key) -> Map.get(opts, key)
          Map.has_key?(opts, Atom.to_string(key)) -> Map.get(opts, Atom.to_string(key))
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp keyword_string_value(opts, key) do
    case List.keyfind(opts, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp unwrap({:ok, data}) when is_map(data), do: data
  defp unwrap({:error, _reason}), do: nil
  defp unwrap(data) when is_map(data), do: data
  defp unwrap(_other), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
