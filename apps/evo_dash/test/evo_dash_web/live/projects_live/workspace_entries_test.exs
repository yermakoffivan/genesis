defmodule EvoDashWeb.ProjectsLive.WorkspaceEntriesTest do
  @moduledoc """
  The BATCHED VCT roster read behind the two dashboard call sites:
  `EvoDashWeb.ProjectsLive.AsyncLoad.load_projects/3` (the Projects page's ONE
  project list) and `EvoDashWeb.HomeLive.Workspace.list/2` (the Assistant's
  project picker).

  Both must resolve the WHOLE workspace roster (members included) in ONE call —
  `EvoGit.VCT.workspace_entries/1` — instead of a roster read plus one
  resolution call per workspace, while preserving the view shapes their
  components consume:
    * Projects → the core's flat `t:EvoGit.VCT.workspace_entry/0` maps VERBATIM
      (`%{slug:, name:, description:, point:, path:, members: [...],
      missing: [...], nested: [...]}`), only non-map rows dropped;
    * Assistant → `%{workspace: entry, members: [%{id:, role:, name:, path:,
      point:}], missing: [%{point:, path:}]}`, members PRIMARY FIRST.

  `async: true` — the `:evogit_vct_server` seam is PROCESS-LOCAL
  (`EvoGit.VCT.server/0` reads the caller's process dictionary) and every fake
  is registered under a unique name, so nothing here mutates a BEAM-global
  another concurrently running module can observe.
  """

  use ExUnit.Case, async: true

  alias EvoDash.NodeContext
  alias EvoDashWeb.HomeLive.Workspace
  alias EvoDashWeb.ProjectsLive.AsyncLoad

  defmodule FakeVCT do
    @moduledoc """
    A stand-in VCT server: answers the two batched list reads and reports every
    request to the test process, so a test can assert how many calls a loader
    made.
    """
    use GenServer

    def start(owner, entries, projects \\ []) do
      name = :"fake_vct_#{System.unique_integer([:positive, :monotonic])}"
      {:ok, _pid} = start_link(name, %{owner: owner, entries: entries, projects: projects})
      name
    end

    def start_link(name, state) do
      GenServer.start_link(__MODULE__, state, name: name)
    end

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, _from, state) do
      send(state.owner, {:vct_request, request})

      case request do
        {:workspace_entries, _opts} -> {:reply, state.entries, state}
        {:projects, _opts} -> {:reply, state.projects, state}
        _other -> {:reply, [], state}
      end
    end
  end

  describe "AsyncLoad.load_projects/3" do
    test "returns the whole flat roster verbatim from ONE batched call" do
      entry = workspace_entry("ws-one", [member("a", "/tmp/a")])

      use_fake_vct([entry])

      assert AsyncLoad.load_projects(false, nil, node()) == [entry]

      assert_received {:vct_request, {:workspace_entries, []}}
      # ONE call: no second roster read, and no per-workspace resolution.
      refute_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_members, _}}
      refute_received {:vct_request, {:workspaces}}
    end

    test "drops roster rows that are not maps and keeps the stored order" do
      first = workspace_entry("ws-a", [member("a", "/tmp/a")])
      second = workspace_entry("ws-b", [])

      use_fake_vct([first, :garbage, nil, second])

      assert AsyncLoad.load_projects(false, nil, node()) == [first, second]

      assert_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_members, _}}
    end

    test "a non-list roster answer degrades to no projects" do
      use_fake_vct(:not_a_list)

      assert AsyncLoad.load_projects(false, nil, node()) == []
      assert_received {:vct_request, {:workspace_entries, []}}
    end

    test "a pending remote context never reads another node's workspaces" do
      use_fake_vct([workspace_entry("ws-one", [])])

      assert AsyncLoad.load_projects(false, "remote-target-id", node()) == []
      refute_received {:vct_request, _request}
    end
  end

  describe "HomeLive.Workspace.list/2" do
    test "resolves the roster from ONE batched call, members primary first" do
      entry =
        workspace_entry("ws-two", [
          member("b", "/tmp/b", "primary"),
          member("a", "/tmp/a", "member")
        ])
        |> Map.put(:missing, [%{"point" => "vct:///projects/gone", "path" => nil}])

      use_fake_vct([entry])

      assert {:ok, %{projects: [], workspaces: [view]}} = Workspace.list(nil, node())
      assert view.workspace == entry

      assert view.members == [
               %{id: "b", role: "primary", name: "b", path: "/tmp/b", point: "vct:///projects/b"},
               %{id: "a", role: "member", name: "a", path: "/tmp/a", point: "vct:///projects/a"}
             ]

      assert view.missing == [%{point: "vct:///projects/gone", path: nil}]

      assert_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_members, _}}
      refute_received {:vct_request, {:workspaces}}
    end

    test "a workspace with no resolved member keeps the empty view and reports every stored ref" do
      entry =
        workspace_entry("ws-degraded", [])
        |> Map.put(:missing, [
          %{"point" => "vct:///projects/a", "path" => "/tmp/a"},
          %{"point" => nil, "path" => "/tmp/b"}
        ])

      use_fake_vct([entry])

      assert {:ok, %{workspaces: [view]}} = Workspace.list(nil, node())
      assert view.workspace == entry
      assert view.members == []

      assert view.missing == [
               %{point: "vct:///projects/a", path: "/tmp/a"},
               %{point: nil, path: "/tmp/b"}
             ]

      assert_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_entries, []}}
    end

    test "the node-aware roster read passes ONE batched answer through" do
      entry = workspace_entry("ws-one", [member("a", "/tmp/a")])

      use_fake_vct([entry])

      assert NodeContext.workspace_entries(node()) == [entry]

      assert_received {:vct_request, {:workspace_entries, []}}
      refute_received {:vct_request, {:workspace_entries, []}}
    end
  end

  # The seam is established in the CALLER's process dictionary, so the local
  # `EvoGit.RemoteNode.call_remote/4` path (an in-process `apply`) reaches it.
  defp use_fake_vct(entries, projects \\ []) do
    name = FakeVCT.start(self(), entries, projects)
    Process.put(:evogit_vct_server, name)
    name
  end

  # The core's flat `t:EvoGit.VCT.workspace_entry/0`.
  defp workspace_entry(slug, members) do
    point = "vct:///workspaces/#{slug}"

    %{
      slug: slug,
      name: slug,
      description: nil,
      point: point,
      path: "/data/vct/workspaces/#{slug}",
      members: members,
      missing: [],
      nested: []
    }
  end

  defp member(id, path, role \\ "member") do
    %{id: id, role: role, name: id, path: path, point: "vct:///projects/#{id}"}
  end
end
