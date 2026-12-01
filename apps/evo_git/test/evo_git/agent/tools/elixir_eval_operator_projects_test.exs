Code.require_file("elixir_eval_fixture_helper.exs", __DIR__)

defmodule EvoGit.Agent.Tools.ElixirEval.OperatorProjectsTest do
  @moduledoc """
  Genuine-Dune operator project discovery and exact-MFA refusal.

  Synchronous because the broker's runtime Task uses the app-global VCT, not
  TaskRegistryCase's process-local VCT seam. Only uniquely named test links
  are inserted and forgotten; the app's reserved links are never changed.
  Approval assertions inspect the app-global CommandApproval pending roster.
  No scheduler settings, environment variables or runtime seams are changed.
  """
  use EvoGit.TaskRegistryCase, async: false

  alias EvoGit.Agent.Tools.ElixirEval
  alias EvoGit.Agent.Tools.ElixirEval.{Authorization, Engine}
  alias EvoGit.{CommandApproval, VCT}
  alias EvoGit.TestSupport.ElixirEvalFixture, as: Fixture

  setup %{store: store, registry: registry, tmp_dir: dir} do
    # DirectAPI deliberately carries registry authority, not arbitrary routing
    # seams; use the same node-local singleton as the real Assistant broker.
    Process.put(:evogit_vct_server, VCT)
    fixture = Fixture.start!(self(), store, registry)
    on_exit(fn -> Fixture.stop(fixture) end)
    Phoenix.PubSub.subscribe(EvoGit.PubSub, CommandApproval.topic())
    token = "operator-project-#{fixture.agent_id}"

    links =
      for suffix <- ["alpha", "beta"] do
        path = Path.expand(Path.join(dir, "#{token}-#{suffix}"))
        refute File.exists?(path)
        {:ok, link} = VCT.link(path, name: "#{token}-#{suffix}")
        on_exit(fn -> assert :ok = GenServer.call(VCT, {:forget, link.point}, 30_000) end)
        link
      end

    %{fixture: fixture, links: links, token: token}
  end

  @moduletag :tmp_dir

  test "projects/0,1 return real Links including missing paths but never reserved links", ctx do
    {:ok, _} = VCT.resolve("vct:///genesis-source")
    expected = VCT.projects()
    assert Enum.all?(ctx.links, &(&1 in expected))
    refute Enum.any?(expected, &(&1.point == "vct:///genesis-source"))
    assert_value(ctx, "EvoGit.VCT.projects()", expected)
    assert_value(ctx, "EvoGit.VCT.projects(limit: 1)", Enum.take(expected, 1))

    assert read(ctx, """
           projects = EvoGit.VCT.projects()
           {Enum.all?(projects, fn link ->
             Atom.to_string(link.__struct__) == "Elixir.EvoGit.VCT.Link"
           end), Enum.any?(projects, fn link -> link.point == "vct:///genesis-source" end)}
           """) == "Result: {true, false}"

    for link <- ctx.links, do: refute(File.exists?(link.path))
    assert_no_approval(ctx)
  end

  test "search/1,2 forward real case-insensitive name, path, point and blank queries", ctx do
    for query <- [
          String.upcase(ctx.token),
          hd(ctx.links).path,
          hd(ctx.links).point,
          "",
          "no-match-#{ctx.token}"
        ] do
      expected = VCT.search(query)
      if query == String.upcase(ctx.token), do: assert(length(expected) == 2)
      if query == "no-match-#{ctx.token}", do: assert(expected == [])
      assert_value(ctx, "EvoGit.VCT.search(#{inspect(query)})", expected)
      assert_value(ctx, "EvoGit.VCT.search(#{inspect(query)}, limit: 1)", Enum.take(expected, 1))
      refute Enum.any?(expected, &(&1.point == "vct:///genesis-source"))
    end

    assert_value(ctx, "EvoGit.VCT.search(\"genesis-source\")", VCT.search("genesis-source"))
    assert_no_approval(ctx)
  end

  test "no VCT mutation is admitted at either interpreted tier and read never escalates", ctx do
    link = hd(ctx.links)
    before = VCT.projects()
    context_before = VCT.global_context()

    for code <- [
          "EvoGit.VCT.link(#{inspect(link.path)})",
          "EvoGit.VCT.link(#{inspect(link.path)}, name: \"forbidden\")",
          "EvoGit.VCT.ensure_link(#{inspect(link.point)}, #{inspect(link.path)})",
          "EvoGit.VCT.ensure_link(#{inspect(link.point)}, #{inspect(link.path)}, name: \"forbidden\")",
          "EvoGit.VCT.forget(#{inspect(link.point)})",
          "EvoGit.VCT.put_global_context(\"forbidden\")"
        ] do
      assert read(ctx, code) =~ "Error: Evaluation rejected a restricted operation."

      for tier <- [:read, :write] do
        output =
          ctx.fixture
          |> Fixture.call_async(fn ->
            {:ok, authority} = Authorization.authorize()
            Engine.run(code, tier, authority, %{timeout_ms: 5_000, max_output_bytes: 16_384})
          end)
          |> Fixture.await()

        assert {:error, message} = output
        assert message =~ "Evaluation rejected a restricted operation."
        assert message =~ "no automatic escalation"
      end

      assert VCT.projects() == before
      assert VCT.global_context() == context_before
      assert_no_approval(ctx)
    end
  end

  test "workspace reads resolve real members, remember missing refs and cover projects", ctx do
    [alpha, beta] = ctx.links
    name = "#{ctx.token}-workspace"
    missing_ref = %{"point" => "vct:///projects/#{ctx.token}-missing-project", "path" => nil}

    assert {:ok, workspace} =
             VCT.create_workspace(
               name,
               [%{"point" => alpha.point}, %{"path" => beta.path}, missing_ref],
               description: "operator workspace"
             )

    on_exit(fn -> assert :ok = GenServer.call(VCT, {:forget, workspace.point}, 30_000) end)

    expected_workspaces = VCT.workspaces()
    assert workspace in expected_workspaces
    assert_value(ctx, "EvoGit.VCT.workspaces()", expected_workspaces)
    assert_value(ctx, "EvoGit.VCT.workspaces(limit: 1)", VCT.workspaces(limit: 1))

    resolution = VCT.workspace_members(name)
    assert {:ok, resolution_map} = resolution
    assert resolution_map.workspace.point == workspace.point
    assert Enum.map(resolution_map.members, & &1.point) == [alpha.point, beta.point]

    # A stored/normalized ref carries all FOUR keys: the id minted from the
    # member's directory name (or the point's last segment), the role by
    # position, the point and the path — nil for a ref that names no OS path.
    assert [resolved_missing] = resolution_map.missing
    assert resolved_missing["point"] == missing_ref["point"]
    assert resolved_missing["path"] == nil
    assert resolved_missing["role"] == "member"
    assert is_binary(resolved_missing["id"])
    assert String.trim(resolved_missing["id"]) != ""

    assert resolution_map.nested == []
    assert_value(ctx, "EvoGit.VCT.workspace_members(#{inspect(name)})", resolution)

    # A project point and its OS path both name the same covered project.
    assert_value(ctx, "EvoGit.VCT.workspaces_for(#{inspect(alpha.point)})", [workspace])
    assert_value(ctx, "EvoGit.VCT.workspaces_for(#{inspect(beta.path)})", [workspace])

    assert workspace in VCT.projects(include_workspaces: true)
    refute workspace in VCT.projects()

    assert_value(
      ctx,
      "EvoGit.VCT.projects(include_workspaces: true)",
      VCT.projects(include_workspaces: true)
    )

    assert_no_approval(ctx)
  end

  defp read(ctx, code) do
    ctx.fixture
    |> Fixture.call_async(fn ->
      ElixirEval.execute(%{"code" => code, "tier" => "read"}, "[system]", "[system]")
    end)
    |> Fixture.await()
  end

  # A workspace resolution is compared with the SAME Link projection for the
  # workspace and its resolved members, while the stored unresolved and nested
  # refs are compared unexpanded and unprojected.
  defp assert_value(ctx, code, {:ok, resolution}) do
    expected =
      {:ok, {project_link(resolution.workspace), Enum.map(resolution.members, &project_link/1)}}

    literal = inspect(expected, limit: :infinity, printable_limit: :infinity)

    assert read(ctx, """
           {:ok, resolution} = (#{code})

           {:ok,
            {{Atom.to_string(resolution.workspace.__struct__),
              Map.update!(Map.from_struct(resolution.workspace), :last_opened_at, fn
                nil -> nil
                timestamp -> DateTime.to_iso8601(timestamp)
              end)},
             Enum.map(resolution.members, fn link ->
               {Atom.to_string(link.__struct__),
                Map.update!(Map.from_struct(link), :last_opened_at, fn
                  nil -> nil
                  timestamp -> DateTime.to_iso8601(timestamp)
                end)}
             end)}} == #{literal}
           """) == "Result: true"

    stored_refs = fn refs -> Enum.map(refs, fn ref -> Map.get(ref, "point") end) end
    expected_refs = inspect(stored_refs.(resolution.missing) ++ stored_refs.(resolution.nested))

    assert read(ctx, """
           {:ok, resolution} = (#{code})
           Enum.map(resolution.missing, fn ref -> Map.get(ref, "point") end) ++
             Enum.map(resolution.nested, fn ref -> Map.get(ref, "point") end)
           """) == "Result: " <> expected_refs
  end

  defp assert_value(ctx, code, expected) do
    # Dune does not intern unadmitted struct alias segments from source literals.
    # Preserve every Link field and its struct identity, rendering only the
    # DateTime as ISO8601 instead of synthesizing a Link/DateTime literal.
    expected = Enum.map(expected, &project_link/1)
    literal = inspect(expected, limit: :infinity, printable_limit: :infinity)

    assert read(ctx, """
           Enum.map((#{code}), fn link ->
             {Atom.to_string(link.__struct__),
              Map.update!(Map.from_struct(link), :last_opened_at, fn
                nil -> nil
                timestamp -> DateTime.to_iso8601(timestamp)
              end)}
           end) == #{literal}
           """) == "Result: true"
  end

  defp project_link(link) do
    {Atom.to_string(link.__struct__),
     Map.update!(Map.from_struct(link), :last_opened_at, fn
       nil -> nil
       timestamp -> DateTime.to_iso8601(timestamp)
     end)}
  end

  defp assert_no_approval(ctx) do
    task_id = ctx.fixture.task_id
    refute Enum.any?(CommandApproval.pending(), &(&1.task_id == task_id))
    refute_received {:approval_requested, %{task_id: ^task_id}}
  end
end
