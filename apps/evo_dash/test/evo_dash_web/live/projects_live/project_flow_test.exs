defmodule EvoDashWeb.ProjectsLive.ProjectFlowTest do
  @moduledoc """
  Pure unit tests for the dashboard's path + roster helpers under the phase-2
  workspace model (`docs/workspace-model.md`), where a PROJECT **IS** A
  WORKSPACE: a project is one or more git repositories behind one editable
  name, and its selection value is the workspace point
  (`vct:///workspaces/<slug>`).

  Covered here:

    * `ProjectFlow.normalize_project_path/1` — the guard that stops relative
      input from being `Path.expand`-joined against the BEAM cwd;
    * `ProjectFlow.normalize_remote_project_path/2` — absolute remote paths
      pass through verbatim, tilde input expands via the injectable
      `:remote_path_expand_runner` seam;
    * `ProjectFlow.absolute_path_for_node?/2` — host-OS-independent absolute
      classification for a remote node;
    * `Project.path_suggestions/2,3` — suggestions come from the loaded
      workspace entries' RESOLVED MEMBER PATHS plus the filesystem;
    * `AsyncLoad.filter_absolute_projects/1` — the renderability filter;
    * `ProjectFlow.link_point_for/2` — the in-memory lookup from a repository
      path to the workspace point that owns it;
    * `ProjectFlow.activate/2` — the SYNCHRONOUS `handle_params/3` half, which
      reads only the already-loaded roster (no RPC, no filesystem probe).

  Pure functions — no LiveView harness and no DB setup. Tests run on Linux CI
  but pin the REMOTE behavior regardless of host OS, so the remote branches use
  a fake non-local node atom.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.AsyncLoad
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.ProjectFlow

  # Differs from `node()` (:nonode@nohost) so the remote branches run; the
  # tests never connect to it.
  @remote_node :"genesis_remote@127.0.0.1"

  describe "normalize_project_path/1" do
    test "rejects blank, whitespace-only, and relative input" do
      for blank <- ["", "   ", "\t\n "] do
        assert {:error, :blank} = ProjectFlow.normalize_project_path(blank)
      end

      # A bare project name ("Test") must never be cwd-joined into the Tauri
      # install dir; "~foo" never expands on any platform; volume-relative
      # ("D:Test") and root-relative ("\\Test") are relative.
      for relative <- ["Test", "D:Test", "\\Test", "~foo", "  Test  "] do
        assert {:error, :relative} = ProjectFlow.normalize_project_path(relative),
               "expected #{inspect(relative)} to be rejected"
      end
    end

    test "accepts Windows drive-letter, UNC/WSL and POSIX absolutes (shape only)" do
      # On Linux CI `Path.expand("D:\\Test")` cwd-joins/mangles — fine: the guard
      # is platform-independent, the filesystem isn't. Never touch the
      # filesystem with Windows paths.
      for windows_path <- ["D:\\Test", "D:/Test", "C:\\foo"] do
        assert {:ok, _expanded} = ProjectFlow.normalize_project_path(windows_path)
      end

      for unc_path <- ["//wsl.localhost/Ubuntu-22.04/home/user/proj", "\\\\server\\share\\proj"] do
        assert {:ok, expanded} = ProjectFlow.normalize_project_path(unc_path)

        # The double-separator UNC prefix must survive (never collapsed).
        assert String.starts_with?(expanded, "//") or String.starts_with?(expanded, "\\\\"),
               "UNC prefix corrupted for #{inspect(unc_path)}: got #{inspect(expanded)}"
      end

      # POSIX absolutes are idempotent, with surrounding whitespace trimmed.
      for posix <- ["/tmp/foo", "  /tmp/foo  "] do
        assert {:ok, "/tmp/foo"} = ProjectFlow.normalize_project_path(posix)
      end
    end

    test "expands a genuine tilde path against the home dir, never the BEAM cwd" do
      assert {:ok, expanded} = ProjectFlow.normalize_project_path("~/foo")
      assert String.starts_with?(expanded, Path.expand("~"))
      assert String.starts_with?(expanded, System.user_home!())

      refute String.contains?(expanded, File.cwd!()),
             "tilde expansion must not be cwd-joined"
    end
  end

  describe "normalize_remote_project_path/2" do
    test "passes POSIX and Windows-absolute paths through verbatim" do
      # `==` equality proves the EXACT input round-tripped: no cwd-join and no
      # drive-letter rewrite by the dashboard's local OS. Shape-only assertions —
      # the function never touches the filesystem.
      for path <- ["/home/user/proj", "C:\\Users\\me\\proj", "D:/stuff", "\\\\server\\share"] do
        assert {:ok, ^path} = ProjectFlow.normalize_remote_project_path(@remote_node, path)
      end
    end

    test "accepts UNC/WSL paths verbatim without corrupting the prefix" do
      for unc_path <- ["//wsl.localhost/Ubuntu-22.04/home/user/proj", "\\\\server\\share\\proj"] do
        assert {:ok, expanded} =
                 ProjectFlow.normalize_remote_project_path(@remote_node, unc_path)

        # `\\` may be normalized to `//`, but never collapsed to one separator.
        assert String.starts_with?(expanded, "//") or String.starts_with?(expanded, "\\\\"),
               "UNC prefix corrupted for #{inspect(unc_path)}: got #{inspect(expanded)}"
      end
    end

    test "rejects blank/relative input and trims surrounding whitespace" do
      for blank <- ["", "   ", "\t\n "] do
        assert {:error, :blank} = ProjectFlow.normalize_remote_project_path(@remote_node, blank)
      end

      # Bare names, relative paths, drive-relative (D:Test), root-relative
      # (\Test) and non-expandable tilde (~foo / off-Windows ~\foo) inputs must
      # never be cwd-joined or locally expanded.
      for relative <- ["foo/bar", "Test", "D:Test", "\\Test", "~foo", "~\\foo", "  foo/bar  "] do
        assert {:error, :relative} =
                 ProjectFlow.normalize_remote_project_path(@remote_node, relative),
               "expected #{inspect(relative)} to be rejected"
      end

      assert {:ok, "/home/user/proj"} =
               ProjectFlow.normalize_remote_project_path(@remote_node, "  /home/user/proj  ")
    end

    test "tilde input is expanded through the injectable remote expand runner" do
      test_pid = self()

      install_expand_runner(fn node, path ->
        send(test_pid, {:expand_called, node, path})
        {:ok, "/remote/home" <> path}
      end)

      assert {:ok, "/remote/home~/proj"} =
               ProjectFlow.normalize_remote_project_path(@remote_node, "  ~/proj  ")

      # The seam receives the node and the TRIMMED input — expansion is fully
      # delegated to the remote runner, never performed against the local home.
      assert_received {:expand_called, @remote_node, "~/proj"}

      # A bare tilde delegates too.
      assert {:ok, "/remote/home~"} =
               ProjectFlow.normalize_remote_project_path(@remote_node, "~")

      assert_received {:expand_called, @remote_node, "~"}
    end

    test "tilde input falls back to the trimmed input when the runner cannot expand" do
      for bad_result <- [{:error, :noconnection}, {:ok, 42}, :ok, {:ok, ["not", "a", "binary"]}] do
        install_expand_runner(fn _node, _path -> bad_result end)

        assert {:ok, "~/proj"} =
                 ProjectFlow.normalize_remote_project_path(@remote_node, "~/proj"),
               "expected the trimmed-input fallback for #{inspect(bad_result)}"
      end
    end

    test "default runner expands tilde via the node-aware RPC chain" do
      # No seam installed → default_remote_path_expand/2 →
      # NodeContext.call_remote(node, Path, :expand, [path]). With the LOCAL node
      # that call executes directly, pinning the end-to-end delegation shape.
      assert {:ok, expanded} = ProjectFlow.normalize_remote_project_path(node(), "~/proj")
      assert expanded == Path.expand("~/proj")
    end
  end

  describe "absolute_path_for_node?/2" do
    test "local node keeps the local Platform.absolute_path?/1 semantics" do
      for path <- ["/home/user/proj", "C:\\work\\repo", "\\\\server\\share"] do
        assert ProjectFlow.absolute_path_for_node?(node(), path)
      end

      for relative <- ["foo/bar", "D:Test", "\\Test", ""] do
        refute ProjectFlow.absolute_path_for_node?(node(), relative)
      end

      for non_binary <- [nil, 42, %{path: "/tmp"}, ["/tmp"]] do
        refute ProjectFlow.absolute_path_for_node?(node(), non_binary)
      end
    end

    test "remote node is host-OS independent and rejects relative/non-binary input" do
      # A Windows dashboard would classify `/home/...` as :volumerelative and a
      # POSIX dashboard would reject `C:\...`.
      for path <- ["/home/user/proj", "/", "C:\\Users\\me\\proj", "D:/stuff", "\\\\server\\share"] do
        assert ProjectFlow.absolute_path_for_node?(@remote_node, path),
               "expected #{inspect(path)} to be absolute for a remote node"
      end

      for relative <- ["foo/bar", "Test", "D:Test", "\\Test", "~foo", ""] do
        refute ProjectFlow.absolute_path_for_node?(@remote_node, relative),
               "expected #{inspect(relative)} to be rejected for a remote node"
      end

      for non_binary <- [nil, 42, %{path: "/tmp"}, ["/tmp"]] do
        refute ProjectFlow.absolute_path_for_node?(@remote_node, non_binary)
      end
    end
  end

  describe "path_suggestions/2 — workspace member paths" do
    test "relative input and non-workspace entries surface nothing" do
      assert Project.path_suggestions("Test", []) == []

      # A plain map is not a workspace entry (`Workspace.resolved_members/1`
      # reads `:members`), so its `:path` never reaches the palette — the
      # roster is workspaces only.
      assert Project.path_suggestions("Test", [%{path: "Test"}]) == []
      assert Project.path_suggestions(node(), "", [%{path: "/tmp"}]) == []
    end

    test "a workspace member path is suggested when the query is a path substring" do
      # NONEXISTENT absolute paths: filesystem suggestions stay empty, so the
      # result is exactly the workspace's member path.
      entry = workspace_entry("vct:///workspaces/alpha", "Alpha", ["/nonexistent/alpha/repo"])

      assert Project.path_suggestions("/nonexistent/alpha", [entry]) == [
               "/nonexistent/alpha/repo"
             ]

      # Case-insensitive infix match on the full member path.
      assert Project.path_suggestions("ALPHA", [entry]) == ["/nonexistent/alpha/repo"]
      assert Project.path_suggestions("/nonexistent/beta", [entry]) == []

      # Only members whose path MATCHES surface — the sibling member does not.
      mixed =
        workspace_entry("vct:///workspaces/alpha", "Alpha", [
          "/nonexistent/alpha/repo",
          "/nonexistent/beta/repo"
        ])

      assert Project.path_suggestions("/nonexistent/alpha", [mixed]) == [
               "/nonexistent/alpha/repo"
             ]
    end

    test "member paths are deduped across workspaces and capped at 8" do
      token = "wsmember#{System.unique_integer([:positive, :monotonic])}"

      entries =
        for index <- 1..10 do
          workspace_entry("vct:///workspaces/#{token}-#{index}", "#{token}-#{index}", [
            "/nonexistent/#{token}/repo-#{index}"
          ])
        end

      result = Project.path_suggestions(token, entries)

      assert length(result) == 8

      assert result ==
               entries
               |> Enum.take(8)
               |> Enum.map(fn entry -> hd(entry.members).path end)
    end

    @tag :tmp_dir
    test "a member path also suggested by the filesystem appears once", %{tmp_dir: tmp_dir} do
      token = "wsdedupe#{System.unique_integer([:positive, :monotonic])}"
      path = Path.join(tmp_dir, token)
      File.mkdir_p!(path)

      entry = workspace_entry("vct:///workspaces/#{token}", token, [path])

      result = Project.path_suggestions(path, [entry])

      assert Enum.count(result, &(&1 == path)) == 1
    end

    @tag :tmp_dir
    test "absolute input yields only absolute suggestions; a trailing slash lists contents",
         %{tmp_dir: tmp_dir} do
      subdir = Path.join(tmp_dir, "alpha")
      File.mkdir_p!(subdir)

      # The tmp dir's own basename appears in its parent listing, so the
      # suggestions are non-empty; every entry must be absolute.
      result = Project.path_suggestions(tmp_dir, [])
      assert result != []
      assert Enum.all?(result, &EvoGit.Platform.absolute_path?/1)

      # A trailing slash lists the directory's OWN contents immediately.
      slash_result = Project.path_suggestions(tmp_dir <> "/", [])
      assert subdir in slash_result
      assert Enum.all?(slash_result, &String.starts_with?(&1, tmp_dir <> "/"))
      refute tmp_dir in slash_result
    end

    test "bare tilde lists the home directory's entries" do
      home = Path.expand("~")

      result = Project.path_suggestions("~", [])

      # Children of home only — home itself must NOT appear (the pre-fix behavior
      # listed the PARENT of home filtered by the home basename). Vacuous-pass on
      # an empty HOME is acceptable: the pin is that home itself never appears.
      assert Enum.all?(result, &String.starts_with?(&1, home <> "/"))
      refute home in result
    end
  end

  describe "path_suggestions/3 — node-aware member filter" do
    test "a remote node keeps cross-OS absolute member paths and drops relative ones" do
      entry =
        workspace_entry("vct:///workspaces/mixed", "Mixed", [
          "/home/user/proj",
          "C:\\work\\repo",
          "relative/repo",
          "D:Test",
          nil
        ])

      # Remote filesystem suggestions degrade to [] (no real daemon answers the
      # RPC against the fake node), so the result IS the filtered members.
      result = Project.path_suggestions(@remote_node, "", [entry])

      assert result == ["/home/user/proj", "C:\\work\\repo"]

      # Case-insensitive infix match on the full member path.
      for query <- ["proj", "Proj", "test/sources"] do
        assert Project.path_suggestions(@remote_node, query, [
                 workspace_entry("vct:///workspaces/proj", "proj", [
                   "/home/test/sources/project"
                 ])
               ]) == ["/home/test/sources/project"]
      end

      assert Project.path_suggestions(@remote_node, "missing", [entry]) == []
    end

    test "the local node keeps its host predicate and drops relative members" do
      entry =
        workspace_entry("vct:///workspaces/local", "Local", [
          "/home/user/proj",
          "relative/repo",
          nil
        ])

      # Empty input produces no filesystem suggestions, so the result is exactly
      # the locally-filtered member paths.
      assert Project.path_suggestions(node(), "", [entry]) == ["/home/user/proj"]
    end
  end

  describe "AsyncLoad.filter_absolute_projects/1" do
    test "keeps every map-shaped roster row and drops anything else" do
      kept = [
        %{path: "/home/user/proj", name: "proj"},
        %{path: "relative/repo"},
        %{path: nil},
        %{},
        workspace_entry("vct:///workspaces/proj", "proj", ["/home/user/proj"]),
        %EvoGit.VCT.Link{point: "vct:///projects/proj", path: "/home/user/proj", name: "proj"}
      ]

      dropped = ["junk", nil, [:a_list], 42]

      assert AsyncLoad.filter_absolute_projects(kept) == kept

      assert AsyncLoad.filter_absolute_projects(dropped) == [],
             "expected every non-map entry to be dropped: #{inspect(dropped)}"

      # Order is preserved and only the map-shaped entries survive a mixed list.
      assert AsyncLoad.filter_absolute_projects(dropped ++ kept) == kept

      # A non-list degrades to [] instead of raising.
      assert AsyncLoad.filter_absolute_projects(nil) == []
      assert AsyncLoad.filter_absolute_projects(%{path: "/tmp"}) == []
    end
  end

  describe "ProjectFlow.link_point_for/2" do
    test "a workspace entry matches one of its MEMBER paths and answers the workspace point" do
      entry =
        workspace_entry("vct:///workspaces/alpha", "Alpha", ["/a", "/b"])

      assert ProjectFlow.link_point_for([entry], "/a") == "vct:///workspaces/alpha"
      assert ProjectFlow.link_point_for([entry], "/b") == "vct:///workspaces/alpha"

      # Exact member path only — a descendant or a substring is not the repo.
      assert ProjectFlow.link_point_for([entry], "/a/sub") == nil
      assert ProjectFlow.link_point_for([entry], "/miss") == nil
      assert ProjectFlow.link_point_for([entry], nil) == nil
      assert ProjectFlow.link_point_for([entry], 42) == nil
    end

    test "a legacy path+point entry matches by its own path" do
      entry = workspace_entry("vct:///workspaces/alpha", "Alpha", ["/a"])

      entries = [%{path: "/b", point: "vct:///projects/b"}, entry]

      assert ProjectFlow.link_point_for(entries, "/b") == "vct:///projects/b"
      assert ProjectFlow.link_point_for(entries, "/a") == "vct:///workspaces/alpha"

      # A matching path with a nil point is skipped, never returned.
      assert ProjectFlow.link_point_for([%{path: "/a", point: nil}], "/a") == nil
      assert ProjectFlow.link_point_for(entries, "/missing") == nil
    end

    test "the FIRST matching entry wins" do
      entries = [
        workspace_entry("vct:///workspaces/first", "First", ["/shared"]),
        workspace_entry("vct:///workspaces/second", "Second", ["/shared"])
      ]

      assert ProjectFlow.link_point_for(entries, "/shared") == "vct:///workspaces/first"
    end

    test "accepts real VCT link structs and ignores unusable input" do
      link = %EvoGit.VCT.Link{
        point: "vct:///projects/x",
        path: "/home/user/x",
        name: "x"
      }

      assert ProjectFlow.link_point_for([link], "/home/user/x") == "vct:///projects/x"

      # Absent, nil and non-binary points are skipped — for a workspace entry
      # too.
      for bad <- [
            [%{path: "/x"}],
            [%{path: "/x", point: nil}],
            [%{path: "/x", point: 123}],
            [%{point: nil, members: [%{path: "/x"}]}],
            [%{point: 123, members: [%{path: "/x"}]}]
          ] do
        assert ProjectFlow.link_point_for(bad, "/x") == nil
      end

      assert ProjectFlow.link_point_for(nil, "/x") == nil
      assert ProjectFlow.link_point_for(%{"path" => "/x"}, "/x") == nil
    end
  end

  describe "ProjectFlow.activate/2 — synchronous activation from the loaded roster" do
    test "a workspace point becomes the selection with its entry name and no OS path" do
      entry =
        workspace_entry("vct:///workspaces/probe", "Probe WS", ["/nonexistent/probe"])

      activated =
        ProjectFlow.activate(socket(projects: [entry]), "vct:///workspaces/probe")

      assert activated.assigns.active_project_path == "vct:///workspaces/probe"

      # A workspace owns no OS path of its own: the selection carries the point
      # and the entry's display name.
      assert activated.assigns.active_project == %{
               name: "Probe WS",
               point: "vct:///workspaces/probe",
               path: nil
             }

      # Every per-checkout fact is reset, and the workspace-edit drafts are no
      # longer page state: the editor owns them (`WorkspaceSettingsComponent`).
      for key <- [
            :workspace_saving,
            :workspace_name_input,
            :workspace_description_input,
            :workspace_member_input
          ] do
        refute Map.has_key?(activated.assigns, key)
      end

      assert activated.assigns.project_palette_open == false
      assert activated.assigns.palette_mode == :menu
      assert activated.assigns.palette_search == ""
      assert activated.assigns.palette_selected_index == 0

      # GitHub state is owned by EvoDashWeb.WorkbenchGitHub, not the page.
      for key <- [:github_status, :github_modal_open, :github_fixing, :github_issues] do
        refute Map.has_key?(activated.assigns, key)
      end
    end

    test "an entry absent from the roster falls back to the point's slug" do
      activated = ProjectFlow.activate(socket(projects: []), "vct:///workspaces/not-loaded")

      assert activated.assigns.active_project == %{
               name: "not-loaded",
               point: "vct:///workspaces/not-loaded",
               path: nil
             }
    end

    test "a genesis task mode settles to evolve_simple" do
      for genesis_mode <- ["genesis_new", "genesis_existing"] do
        activated =
          ProjectFlow.activate(
            socket(projects: [], task_mode: genesis_mode),
            "vct:///workspaces/alpha"
          )

        # A workspace can never scaffold a new repository.
        assert activated.assigns.task_mode == "evolve_simple"

        assert activated.assigns.task_mode_info ==
                 EvoDashWeb.Helpers.mode_info_message("evolve_simple")
      end

      # A non-genesis mode is left exactly as the page had it — `settle_task_mode/1`
      # only rewrites a genesis mode.
      activated = ProjectFlow.activate(socket(projects: [], task_mode: "evolve_simple"), "/abs/x")
      assert activated.assigns.task_mode == "evolve_simple"
      refute Map.has_key?(activated.assigns, :task_mode_info)
    end

    test "a non-point value passes through with no point and no OS path" do
      activated = ProjectFlow.activate(socket(projects: []), "/abs/path")

      assert activated.assigns.active_project_path == "/abs/path"

      # The selection name is the value's raw last segment (no sanitizing: the
      # slug rule refuses a value that is not one canonical segment), and a raw
      # path still carries neither a point nor a path fact of its own.
      assert activated.assigns.active_project == %{
               name: "path",
               point: nil,
               path: nil
             }
    end

    test "a non-binary or blank value is a complete no-op" do
      for value <- [nil, "", 42, %{point: "vct:///workspaces/alpha"}] do
        base = socket(projects: [])

        assert ProjectFlow.activate(base, value) == base,
               "expected #{inspect(value)} to leave the socket untouched"
      end
    end
  end

  # A workspace roster entry: the core's flat `t:EvoGit.VCT.workspace_entry/0`.
  defp workspace_entry(point, name, member_paths) do
    %{
      slug: String.replace_prefix(point, "vct:///workspaces/", ""),
      name: name,
      description: nil,
      point: point,
      path: nil,
      members:
        member_paths
        |> Enum.with_index()
        |> Enum.map(fn {path, index} ->
          %{
            id: "member-#{index + 1}",
            role: if(index == 0, do: "primary", else: "member"),
            name: "member-#{index + 1}",
            path: path,
            point: nil
          }
        end),
      missing: [],
      nested: []
    }
  end

  # The minimal hand-built LiveView socket `activate/2` needs: the roster, the
  # viewed node and a flash map (`put_flash/3` reads it).
  defp socket(assigns) do
    %Phoenix.LiveView.Socket{
      assigns:
        Map.merge(
          %{
            __changed__: nil,
            flash: %{},
            projects: [],
            current_node: node(),
            current_node_id: nil,
            remote?: false
          },
          Map.new(assigns)
        )
    }
  end

  # Installs a fake for the `:remote_path_expand_runner` seam (resolved at CALL
  # time by `normalize_remote_project_path/2` through the chain-scoped
  # `EvoDash.Seam.get/2`), so the override reaches this test's own socket and
  # reaches no other test's page. The seam receives `(node, path)` and must
  # return `{:ok, binary}` for its result to be used.
  defp install_expand_runner(fun) do
    EvoDash.Test.Seam.put(:remote_path_expand_runner, fun)
  end
end

defmodule EvoDashWeb.ProjectsLive.ProjectFlowWorkspaceTest do
  @moduledoc """
  The OFF-PROCESS halves of the workspace-as-project open flow
  (`docs/workspace-model.md` §1/§2):

    * `EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open/2` — resolving a
      selection to its workspace on a node: a workspace point answers its
      loaded entry, a project point answers the workspace whose member list
      covers it, an unregistered repository directory is LINKED and becomes the
      PRIMARY member of a new workspace named after its directory, and anything
      that is not a directory on the node is a refusal;
    * `ProjectFlow.request_open/3` — the LiveView boundary that runs that
      resolution in a supervised `EvoDash.SafeCall` child and answers
      `{{:workspace_opened, seq, node, value}, result}` (the `SafeCall` tag
      travels NESTED), with `:remote_project_loading` holding the in-flight
      value.

  `async: true`: every test boots a PRIVATE VCT instance
  (`EvoDash.Test.IsolatedVCT`, designated through the spawn chain, so the
  `EvoDash.SafeCall` child resolves the same one) and builds its repositories in
  its own `@tag :tmp_dir` tree, so no assertion depends on — or disturbs — the
  run-wide link table.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.ProjectFlow
  alias EvoDashWeb.ProjectsLive.WorkspaceEdit

  setup do
    # A private VCT + store designated for this test's spawn chain: the
    # resolution itself and the `EvoDash.SafeCall` child it spawns both read
    # THIS instance, so no other suite's links are observable here.
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_project_flow_ws_test")
    :ok
  end

  describe "WorkspaceEdit.resolve_open/2 — a workspace point" do
    @tag :tmp_dir
    test "answers the loaded entry of that workspace", %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "alpha-repo")
      workspace = create_workspace!("ws-open-#{unique()}", [path])

      assert {:ok, entry} = WorkspaceEdit.resolve_open(node(), workspace.point)

      assert entry.point == workspace.point
      assert entry.name == workspace.name

      assert [%{path: ^path, role: "primary"} | _rest] = entry.members

      # The point is the workspace's stable selection identity, never the
      # member path (only the explicit slug editor changes it).
      assert entry.point == "vct:///workspaces/#{entry.slug}"
    end

    test "an unknown workspace point is a :not_found refusal" do
      assert {:error, :not_found} =
               WorkspaceEdit.resolve_open(node(), "vct:///workspaces/#{unique()}")
    end
  end

  describe "WorkspaceEdit.resolve_open/2 — a project point" do
    @tag :tmp_dir
    test "answers the workspace whose member list covers that project", %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "beta-repo")
      {:ok, link} = EvoDash.NodeContext.link_project(node(), path, Path.basename(path))
      workspace = create_workspace!("ws-project-#{unique()}", [path])

      assert {:ok, entry} = WorkspaceEdit.resolve_open(node(), link.point)

      assert entry.point == workspace.point
      assert Enum.any?(entry.members, &(&1.point == link.point and &1.path == path))
    end
  end

  describe "WorkspaceEdit.resolve_open/2 — an absolute OS path" do
    @tag :tmp_dir
    test "resolves to the workspace that already owns it, without duplicating it",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "gamma-repo")
      workspace = create_workspace!("ws-owned-#{unique()}", [path])

      assert [%{point: before_point}] = EvoDash.NodeContext.workspace_entries(node())

      # The exact member path — and a path-boundary DESCENDANT of it — both
      # answer the SAME workspace: opening a repo inside the project keeps the
      # project.
      subdir = Path.join(path, "packages")
      File.mkdir_p!(subdir)

      for selection <- [path, subdir] do
        assert {:ok, entry} = WorkspaceEdit.resolve_open(node(), selection)
        assert entry.point == workspace.point
        assert entry.point == before_point
      end

      # Nothing was linked twice and no second workspace was created.
      assert [%{point: ^before_point}] = EvoDash.NodeContext.workspace_entries(node())

      assert Enum.count(EvoGit.VCT.projects(), &(&1.path == path)) == 1
    end

    @tag :tmp_dir
    test "links an unregistered repository and creates a workspace named after its directory",
         %{tmp_dir: tmp_dir} do
      name = "ws-new-#{unique()}"
      path = repo_dir!(tmp_dir, name)

      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == path))

      assert {:ok, entry} = WorkspaceEdit.resolve_open(node(), path)

      # The point is the workspace's own stable selection identity (repointed
      # only by the explicit slug editor); the name defaults to the
      # repository's directory name.
      assert entry.point == "vct:///workspaces/#{name}"
      assert entry.slug == name
      assert entry.name == name
      assert is_binary(entry.path)
      refute entry.path == path

      # That repository is the FIRST (primary) member, and it is now LINKED.
      assert [%{path: ^path, role: "primary"} | _rest] = entry.members

      assert [%EvoGit.VCT.Link{point: project_point, path: ^path}] =
               Enum.filter(EvoGit.VCT.projects(), &(&1.path == path))

      assert Enum.any?(entry.members, &(&1.point == project_point))

      # Exactly one workspace covers it, and re-opening the same path is a
      # no-op that answers the SAME workspace.
      assert [_only] = EvoDash.NodeContext.workspace_entries(node())
      assert {:ok, reopened} = WorkspaceEdit.resolve_open(node(), path)
      assert reopened.point == entry.point
      assert [_still_only] = EvoDash.NodeContext.workspace_entries(node())
    end

    @tag :tmp_dir
    test "a path that is not a directory on the node is an invalid-member refusal",
         %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "missing-#{unique()}", "repo"])

      # An UNUSABLE non-point value is an invalid selection, never a vanished
      # project: `:not_found` is reserved for a workspace POINT that no loaded
      # entry covers.
      assert {:error, {:invalid_member, ^path}} = WorkspaceEdit.resolve_open(node(), path)

      # A refusal links nothing.
      assert EvoGit.VCT.projects() == []
      assert EvoDash.NodeContext.workspace_entries(node()) == []
    end
  end

  describe "WorkspaceEdit.resolve_open/2 — unusable input" do
    test "blank and non-binary values are invalid-member refusals" do
      for value <- ["", "   ", nil, 42, %{path: "/tmp"}] do
        assert {:error, {:invalid_member, ^value}} = WorkspaceEdit.resolve_open(node(), value),
               "expected #{inspect(value)} to be refused"
      end
    end
  end

  describe "WorkspaceEdit.save_details/5 — a blank name" do
    @tag :tmp_dir
    test "refuses with :invalid_name and writes neither the name nor the description",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "save-details-#{unique()}")
      workspace = create_workspace!("ws-save-#{unique()}", [path])
      before = persisted_entry(workspace.point)

      for blank <- ["", "   ", "\t\n ", nil, 42] do
        assert {:error, :invalid_name} =
                 WorkspaceEdit.save_details(node(), workspace.point, blank, "nope", before.name),
               "expected #{inspect(blank)} to be refused"
      end

      # The refusal happens BEFORE any core write, so the description of the
      # same submit never lands either and the identity is untouched.
      entry = persisted_entry(workspace.point)
      assert entry == before
      assert entry.point == workspace.point
      assert entry.name == workspace.name
      assert is_nil(entry.description)
    end
  end

  describe "ProjectFlow.request_open/3 — the awaited LiveView open" do
    @tag :tmp_dir
    test "marks the value in flight, bumps the seq and answers from a supervised child",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "request-open-#{unique()}")
      value = "  #{path}  "

      requested = ProjectFlow.request_open(socket(), value, "MISSING")

      # The marker holds the TRIMMED value; the current selection stays until
      # the result lands and the palette closes immediately.
      assert requested.assigns.workspace_open_requested == path
      assert requested.assigns.remote_project_loading == path
      assert requested.assigns.workspace_open_seq == 1
      assert requested.assigns.project_palette_open == false
      assert requested.assigns.flash == %{}

      # The `EvoDash.SafeCall` tag travels NESTED inside the result message.
      assert_receive {{:workspace_opened, seq, msg_node, ^path}, result}, 30_000

      assert seq == requested.assigns.workspace_open_seq
      assert msg_node == node()

      # `SafeCall.run/1` wraps whatever the child returned, and
      # `WorkspaceEdit.resolve_open/2` answers its OWN `{:ok, entry}` — so the
      # message payload is double-wrapped. The page's continuation
      # (`ProjectsLive.Info.handle/2`) unwraps exactly ONE level through
      # `Info.workspace_result/1` (`{:ok, {:ok, entry}}` → `{:ok, entry}`), so
      # the nested answer below is what it reads.
      assert {:ok, {:ok, entry}} = result
      assert entry.point == "vct:///workspaces/#{Path.basename(path)}"
    end

    @tag :tmp_dir
    test "a repeat request for the SAME in-flight value is a no-op", %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "request-repeat-#{unique()}")

      first = ProjectFlow.request_open(socket(), path, "MISSING")

      assert first.assigns.workspace_open_requested == path
      assert first.assigns.workspace_open_seq == 1

      second = ProjectFlow.request_open(first, path, "MISSING")

      # The early return neither bumps the seq nor spawns a second child.
      assert second == first
      assert second.assigns.workspace_open_seq == 1

      assert_receive {{:workspace_opened, 1, msg_node, ^path}, {:ok, {:ok, _entry}}}, 30_000
      assert msg_node == node()

      # ONE child, so ONE message. The equality above already proves the
      # early-return branch; this short margin (5× the 10 ms test debounce) only
      # catches a regression that spawns anyway.
      refute_receive {{:workspace_opened, 2, _node, ^path}, _result}, 50
    end

    test "a blank value flashes the refusal and sets no loading marker" do
      base = socket()

      for blank <- ["", "   ", "\t\n "] do
        refused = ProjectFlow.request_open(base, blank, "MISSING #{inspect(blank)}")

        assert refused.assigns.flash["error"] == "MISSING #{inspect(blank)}"
        refute Map.has_key?(refused.assigns, :workspace_open_requested)
        refute Map.has_key?(refused.assigns, :remote_project_loading)
        refute Map.has_key?(refused.assigns, :workspace_open_seq)
      end

      # A non-binary value takes the same refusal path.
      refused = ProjectFlow.request_open(base, nil, "MISSING NIL")
      assert refused.assigns.flash["error"] == "MISSING NIL"
      refute Map.has_key?(refused.assigns, :workspace_open_requested)
    end

    # ─── The CONNECTION GATE ─────────────────────────────────────────────────
    # `request_open/3` is reached by every open/select flow, so it carries the
    # page's own gate: a disconnected render or a connecting/pending remote
    # target must never resolve (or link) anything against the wrong node.

    @tag :tmp_dir
    test "a DISCONNECTED render returns the socket unchanged and links nothing",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "request-disconnected-#{unique()}")
      base = disconnected_socket()

      refused = ProjectFlow.request_open(base, path, "MISSING")

      # Byte-identical: no in-flight marker, no seq bump, no palette change.
      assert refused == base
      assert Map.get(refused.assigns, :workspace_open_requested) == nil
      assert Map.get(refused.assigns, :remote_project_loading) == nil
      assert Map.get(refused.assigns, :workspace_open_seq) == nil
      assert_nothing_opened(refused, path)

      # … and the SAME value IS resolvable here, so the silence above is the
      # gate and not an unresolvable fixture.
      assert {:ok, entry} = WorkspaceEdit.resolve_open(node(), path)
      assert entry.point == "vct:///workspaces/#{Path.basename(path)}"
    end

    @tag :tmp_dir
    test "a PENDING remote target returns the socket unchanged and links nothing",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "request-pending-remote-#{unique()}")

      # `ModelSelectionScope.pending_remote?/1`: a target id is selected while
      # the viewed node is still the local BEAM. The remote status is
      # `:connected`, so ONLY the pending-target gate can refuse here.
      base =
        socket(%{
          current_node_id: "target-#{unique()}",
          current_node: node(),
          remote_status: %{phase: :connected},
          workspace_open_seq: 7,
          workspace_open_requested: nil,
          remote_project_loading: nil
        })

      refused = ProjectFlow.request_open(base, path, "MISSING")

      assert refused == base
      assert refused.assigns.workspace_open_requested == nil
      assert refused.assigns.remote_project_loading == nil
      assert refused.assigns.workspace_open_seq == 7
      assert_nothing_opened(refused, path)
    end

    @tag :tmp_dir
    test "an ACTIVE remote gate returns the socket unchanged and links nothing",
         %{tmp_dir: tmp_dir} do
      path = repo_dir!(tmp_dir, "request-gated-#{unique()}")

      # `RemoteGateComponents.gate_active?/1`: the target is mid-connect.
      base =
        socket(%{
          current_node_id: "target-#{unique()}",
          remote_status: %{phase: :connecting},
          workspace_open_seq: 3,
          workspace_open_requested: nil,
          remote_project_loading: nil
        })

      refused = ProjectFlow.request_open(base, path, "MISSING")

      assert refused == base
      assert refused.assigns.workspace_open_requested == nil
      assert refused.assigns.remote_project_loading == nil
      assert refused.assigns.workspace_open_seq == 3
      assert_nothing_opened(refused, path)
    end
  end

  # A gated open leaves NO trace: the palette stays as it was, no supervised
  # child reports back, and the private registry/roster of this test is empty.
  defp assert_nothing_opened(socket, path) do
    refute Map.has_key?(socket.assigns, :project_palette_open)
    refute_receive {{:workspace_opened, _seq, _node, ^path}, _result}, 50
    assert EvoGit.VCT.projects() == []
    assert EvoDash.NodeContext.workspace_entries(node()) == []
  end

  # A real repository directory inside this test's own tmp tree.
  defp repo_dir!(tmp_dir, name) do
    path = Path.join(tmp_dir, name)
    File.mkdir_p!(path)
    path
  end

  # The requested workspace entry, read back from the node's registry.
  defp persisted_entry(point) do
    EvoDashWeb.ProjectsLive.Workspace.entry(
      EvoDash.NodeContext.workspace_entries(node()),
      point
    )
  end

  # Links every path as a project link and creates the workspace over them IN
  # ORDER (the first is primary) on the private VCT instance.
  defp create_workspace!(name, paths) do
    members =
      Enum.map(paths, fn path ->
        {:ok, link} = EvoDash.NodeContext.link_project(node(), path, Path.basename(path))
        %{"path" => path, "point" => link.point}
      end)

    {:ok, workspace} =
      EvoDash.NodeContext.create_workspace(node(), name, nil, members, [])

    workspace
  end

  defp unique, do: System.unique_integer([:positive, :monotonic])

  # The minimal hand-built LiveView socket `request_open/3` reads: the viewed
  # node, the roster, a flash map (`put_flash/3` reads it) and — because
  # `request_open/3` carries the page's connection gate — a live transport
  # (`transport_pid`), i.e. the CONNECTED half of a mounted page.
  defp socket(overrides \\ %{}) when is_map(overrides) do
    %Phoenix.LiveView.Socket{
      transport_pid: self(),
      assigns:
        Map.merge(
          %{
            __changed__: nil,
            flash: %{},
            projects: [],
            current_node: node(),
            current_node_id: nil,
            remote?: false
          },
          Map.new(overrides)
        )
    }
  end

  # The DISCONNECTED static render: `transport_pid` nil, which the gate reads
  # through `Phoenix.LiveView.connected?/1`.
  defp disconnected_socket(overrides \\ %{}) do
    %{socket(overrides) | transport_pid: nil}
  end
end

defmodule EvoDashWeb.ProjectsLive.ProjectFlowVctTest do
  @moduledoc """
  DB-backed Virtual Context Tree (VCT) project-registry coverage.

  `async: true` on a PRIVATE registry: `EvoDash.Test.IsolatedVCT.isolate!/1`
  boots one uniquely-named `EvoGit.VCT` over its own store and designates it
  through this test's spawn chain, so the link table this test writes is its
  own — no other suite observes it and nothing here can disturb another test's
  fixtures (no whole-table clear, no cross-suite rows).
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.AsyncLoad
  alias EvoDashWeb.ProjectsLive.ProjectFlow

  setup do
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_project_flow_vct_test")
    :ok
  end

  test "a linked path is exposed by the registry once and re-linking keeps its point" do
    unique = System.unique_integer([:positive])
    path = Path.join(System.tmp_dir!(), "genesis-vct-flow-#{unique}")
    name = "genesis-vct-flow-#{unique}"

    assert {:ok, %EvoGit.VCT.Link{} = link} = EvoGit.VCT.link(path, name: name)

    assert link.path == path
    assert link.name == name
    assert is_binary(link.point)

    projects = EvoGit.VCT.projects()

    assert Enum.any?(projects, &(&1.point == link.point and &1.path == path)),
           "expected the link to appear in the project registry"

    # Re-linking the same OS path refreshes it and KEEPS the point; the
    # registry must not accumulate a duplicate row for that path.
    assert {:ok, relinked} = EvoGit.VCT.link(path, name: name)
    assert relinked.point == link.point

    assert [%EvoGit.VCT.Link{point: point}] =
             Enum.filter(EvoGit.VCT.projects(), &(&1.path == path))

    assert point == link.point

    # The dashboard's pure lookup and renderability filter operate on the REAL
    # rows.
    assert ProjectFlow.link_point_for(EvoGit.VCT.projects(), path) == link.point
    assert ProjectFlow.link_point_for([link], path) == link.point

    assert Enum.any?(
             AsyncLoad.filter_absolute_projects(EvoGit.VCT.projects()),
             &(&1.point == link.point)
           )
  end
end
