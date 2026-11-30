defmodule EvoGit.Agent.Tools.SharedTest do
  @moduledoc """
  `async: true` — pure `EvoGit.Agent.Tools.Shared` functions plus process-local
  `:foreign_repos` / `:member_worktrees` / `:workspace_context_root` state (set
  and cleared within each test); no BEAM-global state or shared ETS. The
  workspace path-confinement cases use the per-test `:tmp_dir` tag.
  """

  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias EvoGit.Agent.Tools.Shared

  # The wait-budget spellings `job_output` honours, in priority order.
  @budget_keys ["timeout_ms", "timeout", "timeoutMs"]

  describe "normalize_relpath/1" do
    test "normalizes bare path to ./ prefix" do
      assert Shared.normalize_relpath("foo/bar") == "./foo/bar"
    end

    test "keeps ./-prefixed path as-is" do
      assert Shared.normalize_relpath("./foo/bar") == "./foo/bar"
    end

    test "normalizes empty string to ./" do
      assert Shared.normalize_relpath("") == "./"
    end

    test "normalizes dot to ./" do
      assert Shared.normalize_relpath(".") == "./"
    end

    test "returns error tuple on absolute paths (does not raise)" do
      assert {:error, message} = Shared.normalize_relpath("/etc/passwd")
      assert message =~ "absolute"
      assert message =~ "relative to the repository root"
    end

    test "returns error tuple on Windows absolute paths" do
      assert {:error, message} = Shared.normalize_relpath("C:\\Users\\file.txt")
      assert message =~ "absolute"
      assert message =~ "relative to the repository root"
    end

    test "returns error tuple on forward-slash UNC absolute paths" do
      assert {:error, message} = Shared.normalize_relpath("//wsl.localhost/Ubuntu-22.04/x")
      assert message =~ "absolute"
      assert message =~ "//wsl.localhost/Ubuntu-22.04/x"
      assert message =~ "relative to the repository root"
    end

    test "returns error tuple on backslash UNC absolute paths" do
      path = "\\\\wsl.localhost\\Ubuntu-22.04\\x"
      assert {:error, message} = Shared.normalize_relpath(path)
      assert message =~ "absolute"
      # The message embeds the inspect-ed path (backslashes doubled).
      assert message =~ inspect(path)
      assert message =~ "relative to the repository root"
    end

    test "strips trailing slashes" do
      assert Shared.normalize_relpath("foo/") == "./foo"
    end

    test "trims backslash separators in relative paths" do
      assert Shared.normalize_relpath("foo\\bar") == "./foo/bar"
    end

    test "trims leading and trailing backslashes" do
      assert Shared.normalize_relpath("\\foo\\bar\\") == "./foo/bar"
    end

    test "handles single segment" do
      assert Shared.normalize_relpath("lib") == "./lib"
    end

    test "handles root path ./" do
      assert Shared.normalize_relpath("./") == "./"
    end
  end

  describe "is_child_or_same_node?/2" do
    test "root encompasses everything" do
      assert Shared.is_child_or_same_node?("./", "./foo/bar") == true
    end

    test "same path matches" do
      assert Shared.is_child_or_same_node?("./foo", "./foo") == true
    end

    test "child matches parent" do
      assert Shared.is_child_or_same_node?("./foo", "./foo/bar") == true
    end

    test "sibling does not match" do
      assert Shared.is_child_or_same_node?("./foo", "./bar") == false
    end

    test "parent does not match child" do
      assert Shared.is_child_or_same_node?("./foo/bar", "./foo") == false
    end

    test "root matches root" do
      assert Shared.is_child_or_same_node?("./", "./") == true
    end
  end

  describe "validate_file_scope/3" do
    test "allows file within node" do
      repo_path = "/home/user/repo"
      expanded = "/home/user/repo/lib/app.ex"
      assert Shared.validate_file_scope(expanded, "./lib", repo_path) == :ok
    end

    test "allows file at node root" do
      repo_path = "/home/user/repo"
      expanded = "/home/user/repo/lib/app.ex"
      assert Shared.validate_file_scope(expanded, "./lib", repo_path) == :ok
    end

    test "rejects file outside node" do
      repo_path = "/home/user/repo"
      expanded = "/home/user/repo/test/app_test.exs"
      result = Shared.validate_file_scope(expanded, "./lib", repo_path)
      assert {:error, _msg} = result
    end

    test "returns error (not a crash) for absolute path outside the repo" do
      repo_path = "/home/user/repo"
      expanded = "/tmp/test_simple.c"
      result = Shared.validate_file_scope(expanded, "./lib", repo_path)
      assert {:error, message} = result
      assert message =~ "outside the repository root"
      assert message =~ "relative to the repository root"
      assert message =~ "/tmp/test_simple.c"
    end

    test "returns error for absolute path even when node is root" do
      repo_path = "/home/user/repo"
      expanded = "/etc/passwd"
      result = Shared.validate_file_scope(expanded, "./", repo_path)
      assert {:error, message} = result
      assert message =~ "outside the repository root"
    end

    test "allows any file when node_path is nil" do
      repo_path = "/home/user/repo"
      expanded = "/home/user/repo/any/path.ex"
      assert Shared.validate_file_scope(expanded, nil, repo_path) == :ok
    end

    test "rejects write path inside a read-only foreign repository" do
      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: "/home/user/orig", writable: false}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      result =
        Shared.validate_file_scope("/home/user/orig/lib/app.ex", "./lib", "/home/user/repo")

      assert {:error, message} = result
      refute result == :ok
      assert message =~ "read-only foreign repository"
      assert message =~ "/home/user/orig"
    end

    test "rejects write path inside a read-only foreign repository with a multi-byte root" do
      # Regression: byte-vs-grapheme prefix mismatch made every path under a
      # non-ASCII root look like "not in any repo" — bypassing this gate.
      foreign_root = "/home/user/a—b/orig"

      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: foreign_root, writable: false}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      result =
        Shared.validate_file_scope(foreign_root <> "/lib/app.ex", "./lib", "/home/user/repo")

      assert {:error, message} = result
      assert message =~ "read-only foreign repository"
      assert message =~ foreign_root
    end

    test "rejects write path nested deep inside a read-only foreign repository" do
      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: "/home/user/orig", writable: false}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      result =
        Shared.validate_file_scope(
          "/home/user/orig/deep/nested/file.ex",
          "./lib",
          "/home/user/repo"
        )

      assert {:error, message} = result
      assert message =~ "read-only foreign repository"
      assert message =~ "/home/user/orig"
    end

    test "allows write path inside a writable foreign repository" do
      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: "/home/user/orig", writable: true}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      assert Shared.validate_file_scope("/home/user/orig/lib/app.ex", "./lib", "/home/user/orig") ==
               :ok
    end

    test "allows file in primary repo even when a read-only foreign repo is registered" do
      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: "/home/user/orig", writable: false}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      assert Shared.validate_file_scope("/home/user/repo/lib/app.ex", "./lib", "/home/user/repo") ==
               :ok
    end

    test "allows file when no foreign repos are registered" do
      Process.put(:foreign_repos, [])
      on_exit(fn -> Process.delete(:foreign_repos) end)

      assert Shared.validate_file_scope("/home/user/repo/lib/app.ex", "./lib", "/home/user/repo") ==
               :ok
    end
  end

  describe "validate_file_scope/4 (custom formatter)" do
    test "returns the custom formatter's message for an out-of-node path" do
      repo_path = "/home/user/repo"
      expanded = "/home/user/repo/doc"

      # A DIRECTORY target (CONTEXT.md's owning directory) is not a plain file,
      # so callers pass their own formatter; the scope math is unchanged and the
      # formatter receives the REPO-RELATIVE target plus the node path.
      formatter = fn target, node -> "CUSTOM out-of-scope #{target} for nodes under #{node}" end

      assert Shared.validate_file_scope(expanded, "./src", repo_path, formatter) ==
               {:error, "CUSTOM out-of-scope doc for nodes under ./src"}
    end

    test "still returns :ok for an in-node path, a descendant and a nil node_path" do
      repo_path = "/home/user/repo"
      formatter = fn target, node -> "CUSTOM #{target} #{node}" end

      assert Shared.validate_file_scope("/home/user/repo/src", "./src", repo_path, formatter) ==
               :ok

      assert Shared.validate_file_scope(
               "/home/user/repo/src/deep/nested",
               "./src",
               repo_path,
               formatter
             ) == :ok

      assert Shared.validate_file_scope("/home/user/repo/anywhere", nil, repo_path, formatter) ==
               :ok
    end

    test "a custom formatter does not bypass the read-only foreign repo path check" do
      Process.put(:foreign_repos, [
        %EvoGit.Core.ForeignRepo{id: "orig", root: "/home/user/orig", writable: false}
      ])

      on_exit(fn -> Process.delete(:foreign_repos) end)

      formatter = fn target, node -> "CUSTOM #{target} #{node}" end

      assert {:error, message} =
               Shared.validate_file_scope(
                 "/home/user/orig/src",
                 "./src",
                 "/home/user/repo",
                 formatter
               )

      assert message =~ "read-only foreign repository"
      refute message =~ "CUSTOM"
    end
  end

  describe "format_context_scope_error/2" do
    test "teaches who owns the update and where the finding belongs" do
      message = Shared.format_context_scope_error("doc", "./src")

      assert message =~ "Cannot modify CONTEXT.md at 'doc'."
      assert message =~ "You are assigned to work within './src'"
      assert message =~ "outside your scope"
      assert message =~ "The agent that owns 'doc' (or its parent) must make that update"
      assert message =~ "Put the finding in your report instead"

      # The remedy is not left to the model to invent: it must not write the
      # file from here, and the owning node's agent acts on the report.
      assert message =~ "do not write it from here"
      assert message =~ "the agent that owns that node can act on it"
    end

    test "differs from the default FILE formatter (directory-specific remedy)" do
      context_message = Shared.format_context_scope_error("doc", "./src")
      file_message = Shared.format_scope_error("doc/notes.md", "./src")

      assert context_message =~ "Cannot modify CONTEXT.md at 'doc'."
      refute context_message =~ "notes.md"
      assert file_message =~ "Cannot modify 'doc/notes.md'."
      refute file_message =~ "CONTEXT.md"
    end
  end

  describe "fetch_array_arg/2" do
    test "returns a real list unchanged" do
      assert Shared.fetch_array_arg(%{"args" => ["-n", "foo", "."]}, "args") ==
               {:ok, ["-n", "foo", "."]}
    end

    test "recovers a JSON-encoded string array transparently" do
      encoded = Jason.encode!(["-n", "foo", "."])
      assert Shared.fetch_array_arg(%{"args" => encoded}, "args") == {:ok, ["-n", "foo", "."]}
    end

    test "recovers a JSON-encoded array containing integers (coerced to strings)" do
      encoded = Jason.encode!(["-n", 123, "."])
      assert Shared.fetch_array_arg(%{"args" => encoded}, "args") == {:ok, ["-n", "123", "."]}
    end

    test "returns error for a non-JSON string" do
      result = Shared.fetch_array_arg(%{"args" => "not-json"}, "args")
      assert {:error, message} = result
      assert message =~ "must be an array"
    end

    test "returns error for a JSON string that decodes to a map, not a list" do
      encoded = Jason.encode!(%{"key" => 1})
      result = Shared.fetch_array_arg(%{"args" => encoded}, "args")
      assert {:error, message} = result
      assert message =~ "must be an array"
    end

    test "error message explains the double-encoding problem and is actionable" do
      encoded = Jason.encode!(["-n", "foo", "."])
      result = Shared.fetch_array_arg(%{"args" => encoded <> "}"}, "args")
      assert {:error, message} = result
      assert message =~ "must be an array"
      assert message =~ "JSON-encoded string"
      assert message =~ "Pass a real JSON array"
    end

    test "returns error for a non-binary, non-list value" do
      result = Shared.fetch_array_arg(%{"args" => 42}, "args")
      assert {:error, message} = result
      assert message =~ "must be an array"
    end

    test "returns error for a missing key" do
      result = Shared.fetch_array_arg(%{}, "args")
      assert {:error, message} = result
      assert message =~ "Missing required argument"
    end
  end

  describe "fetch_optional_boolean_arg/3" do
    test "returns the value when it is a boolean" do
      assert Shared.fetch_optional_boolean_arg(%{"commit" => false}, "commit", true) ==
               {:ok, false}

      assert Shared.fetch_optional_boolean_arg(%{"commit" => true}, "commit", false) ==
               {:ok, true}
    end

    test "returns the default when the key is absent" do
      assert Shared.fetch_optional_boolean_arg(%{}, "commit", true) == {:ok, true}
      assert Shared.fetch_optional_boolean_arg(%{}, "parents", true) == {:ok, true}
    end

    test "returns an error when the value is not a boolean" do
      assert {:error, message} =
               Shared.fetch_optional_boolean_arg(%{"commit" => "yes"}, "commit", true)

      assert message =~ "commit must be a boolean"
    end
  end

  describe "get_optional_string/3" do
    test "returns the value directly when it is a binary" do
      assert Shared.get_optional_string(%{"path" => "lib"}, "path", "./") == "lib"
    end

    test "returns the default when the key is absent" do
      assert Shared.get_optional_string(%{}, "path", "./") == "./"
    end

    test "coerces non-binary values to string via to_string/1" do
      assert Shared.get_optional_string(%{"path" => 42}, "path", "./") == "42"
    end
  end

  describe "get_optional_integer/3" do
    test "returns the value directly when it is an integer" do
      assert Shared.get_optional_integer(%{"context" => 5}, "context", 3) == 5
    end

    test "returns the default when the key is absent" do
      assert Shared.get_optional_integer(%{}, "context", 3) == 3
    end

    test "parses a valid integer binary" do
      assert Shared.get_optional_integer(%{"context" => "5"}, "context", 3) == 5
    end

    test "falls back to default on an unparseable binary (does not crash)" do
      assert Shared.get_optional_integer(%{"context" => "abc"}, "context", 3) == 3
    end

    test "falls back to default on a non-integer, non-binary value" do
      assert Shared.get_optional_integer(%{"context" => true}, "context", 3) == 3
    end
  end

  describe "get_optional_boolean/3" do
    test "returns the value directly when it is a boolean" do
      assert Shared.get_optional_boolean(%{"search_notes" => true}, "search_notes", true) == true

      assert Shared.get_optional_boolean(%{"search_notes" => false}, "search_notes", true) ==
               false
    end

    test "returns the default when the key is absent" do
      assert Shared.get_optional_boolean(%{}, "search_notes", true) == true
    end

    test "interprets truthy string variants as true" do
      for val <- ["true", "True", "TRUE", "1"] do
        assert Shared.get_optional_boolean(%{"search_notes" => val}, "search_notes", false) ==
                 true
      end
    end

    test "treats other strings as false (falls back to default)" do
      assert Shared.get_optional_boolean(%{"search_notes" => "yes"}, "search_notes", false) ==
               false
    end
  end

  describe "fetch_duration_ms/2" do
    test "accepts an integer as-is" do
      assert Shared.fetch_duration_ms(%{"timeout_ms" => 300}, @budget_keys) == {:ok, 300}
      assert Shared.fetch_duration_ms(%{"timeout_ms" => 0}, @budget_keys) == {:ok, 0}
    end

    test "truncates a float" do
      assert Shared.fetch_duration_ms(%{"timeout_ms" => 300.9}, @budget_keys) == {:ok, 300}
      assert Shared.fetch_duration_ms(%{"timeout_ms" => 1.5}, @budget_keys) == {:ok, 1}
    end

    test "accepts a numeric string, with or without a unit suffix" do
      for {value, expected} <- [
            {"60000", 60_000},
            {"60000ms", 60_000},
            {"60 s", 60_000},
            {"60s", 60_000},
            {"60S", 60_000},
            {"2m", 120_000},
            {"1.5s", 1_500},
            {" 300 ", 300}
          ] do
        assert Shared.fetch_duration_ms(%{"timeout_ms" => value}, @budget_keys) ==
                 {:ok, expected},
               "#{inspect(value)} must parse as #{expected} ms"
      end
    end

    test "rejects every unusable value shape" do
      # The WHOLE value must parse — no numeric-prefix truncation — and a blank or
      # unit-less-fractional string is not a duration either.
      for value <- ["", "soon", "1h30m", "60000abc", "1.5", nil, true, [300], %{ms: 300}] do
        assert Shared.fetch_duration_ms(%{"timeout_ms" => value}, @budget_keys) == :error,
               "#{inspect(value)} must be unusable"
      end
    end

    test "returns :error for a non-map args value" do
      assert Shared.fetch_duration_ms(nil, @budget_keys) == :error
      assert Shared.fetch_duration_ms("nope", "timeout_ms") == :error
      assert Shared.fetch_duration_ms([timeout_ms: 300], @budget_keys) == :error
    end

    test "returns :error when no key is present" do
      assert Shared.fetch_duration_ms(%{}, @budget_keys) == :error
      assert Shared.fetch_duration_ms(%{"max_bytes" => 10}, @budget_keys) == :error
    end

    test "falls through a present-but-unusable key to a later one" do
      # This is what makes `timeout` (or `timeoutMs`) win when `timeout_ms` holds
      # something unusable — the caller gets a budget, not the tool's default.
      assert Shared.fetch_duration_ms(
               %{"timeout_ms" => "soon", "timeout" => 300},
               @budget_keys
             ) == {:ok, 300}

      assert Shared.fetch_duration_ms(
               %{"timeout_ms" => "", "timeout" => nil, "timeoutMs" => "2m"},
               @budget_keys
             ) == {:ok, 120_000}
    end

    test "tries the keys in the ORDER it is given" do
      assert Shared.fetch_duration_ms(
               %{"timeout" => 300, "timeoutMs" => 400},
               @budget_keys
             ) == {:ok, 300}

      assert Shared.fetch_duration_ms(
               %{"timeout" => 300, "timeoutMs" => 400},
               ["timeoutMs", "timeout"]
             ) == {:ok, 400}
    end

    test "accepts a single key as well as a list" do
      assert Shared.fetch_duration_ms(%{"timeout" => 250}, "timeout") == {:ok, 250}
      assert Shared.fetch_duration_ms(%{"timeout_ms" => 250}, "timeout") == :error
    end

    test "does NOT clamp (that is the caller's job)" do
      assert Shared.fetch_duration_ms(%{"timeout_ms" => -5}, @budget_keys) == {:ok, -5}

      assert Shared.fetch_duration_ms(%{"timeout_ms" => 90_000_000}, @budget_keys) ==
               {:ok, 90_000_000}
    end
  end

  describe "get_duration_ms/3" do
    test "returns the fetched duration when a key yields one" do
      assert Shared.get_duration_ms(%{"timeout" => "2m"}, ["timeout_ms", "timeout"], 8_000) ==
               120_000
    end

    test "returns the default when no key yields a usable value" do
      assert Shared.get_duration_ms(%{}, ["timeout_ms", "timeout"], 8_000) == 8_000
      assert Shared.get_duration_ms(%{"timeout_ms" => "soon"}, ["timeout_ms"], 8_000) == 8_000
    end

    test "does NOT clamp the fetched value either" do
      assert Shared.get_duration_ms(%{"timeout_ms" => -5}, ["timeout_ms"], 8_000) == -5
    end
  end

  describe "validate_file_scope/4 - ordinary (non-workspace) node confinement" do
    test "refuses an absolute target outside the repository root", %{tmp_dir: tmp_dir} do
      node_dir = Path.join(tmp_dir, "node")
      outside = Path.join(tmp_dir, "outside")
      File.mkdir_p!(node_dir)
      File.mkdir_p!(outside)

      assert {:error, message} =
               Shared.validate_file_scope(
                 Path.join(outside, "CONTEXT.md"),
                 ".",
                 node_dir,
                 &Shared.format_context_scope_error/2
               )

      assert message =~ "outside the repository root"
      assert message =~ Path.join(outside, "CONTEXT.md")
    end

    test "allows a target inside the node directory", %{tmp_dir: tmp_dir} do
      node_dir = Path.join(tmp_dir, "node")
      File.mkdir_p!(Path.join(node_dir, "src"))

      assert Shared.validate_file_scope(
               Path.join([node_dir, "src", "CONTEXT.md"]),
               ".",
               node_dir,
               &Shared.format_context_scope_error/2
             ) == :ok
    end

    test "allows a not-yet-existing nested target inside the node directory", %{tmp_dir: tmp_dir} do
      node_dir = Path.join(tmp_dir, "node")
      File.mkdir_p!(node_dir)

      assert Shared.validate_file_scope(
               Path.join([node_dir, "deep", "new", "CONTEXT.md"]),
               ".",
               node_dir,
               &Shared.format_context_scope_error/2
             ) == :ok
    end

    test "a target outside the ASSIGNED node uses the caller's context formatter", %{
      tmp_dir: tmp_dir
    } do
      node_dir = Path.join(tmp_dir, "node")
      File.mkdir_p!(Path.join(node_dir, "other"))

      assert {:error, message} =
               Shared.validate_file_scope(
                 Path.join([node_dir, "other", "CONTEXT.md"]),
                 "./lib",
                 node_dir,
                 &Shared.format_context_scope_error/2
               )

      assert message =~ "Cannot modify CONTEXT.md"
      assert message =~ "./lib"
    end

    test "the ordinary scope stays LEXICAL — a symlinked child is allowed", %{tmp_dir: tmp_dir} do
      node_dir = Path.join(tmp_dir, "node")
      File.mkdir_p!(node_dir)

      linked_project = Path.join(tmp_dir, "linked_project")
      File.mkdir_p!(linked_project)
      File.ln_s!(linked_project, Path.join(node_dir, "lib"))

      # No `:member_worktrees` marker: the pre-existing lexical node-scope math
      # runs. A WORKSPACE agent is the one that RESOLVES symlinks — see the
      # workspace-scope describe below.
      assert Shared.validate_file_scope(
               Path.join([node_dir, "lib", "CONTEXT.md"]),
               ".",
               node_dir,
               &Shared.format_context_scope_error/2
             ) == :ok
    end
  end

  describe "validate_file_scope/4 - workspace member scope" do
    setup %{tmp_dir: tmp_dir} do
      member_a = Path.join(tmp_dir, "member_a")
      member_b = Path.join(tmp_dir, "member_b")
      view = Path.join(tmp_dir, "view")
      Enum.each([member_a, member_b, view], &File.mkdir_p!/1)
      File.mkdir_p!(Path.join(member_a, "lib"))

      Process.put(:member_worktrees, %{"a" => member_a, "b" => member_b})
      on_exit(fn -> Process.delete(:member_worktrees) end)

      %{member_a: member_a, member_b: member_b, view: view}
    end

    test "allows a write inside one of this agent's member worktrees", %{
      member_a: member_a,
      view: view
    } do
      assert Shared.validate_file_scope(
               Path.join([member_a, "lib", "app.ex"]),
               "./lib",
               view
             ) == :ok
    end

    test "allows a not-yet-existing nested target inside a member worktree", %{
      member_b: member_b,
      view: view
    } do
      assert Shared.validate_file_scope(Path.join([member_b, "new", "file.ex"]), "./", view) ==
               :ok
    end

    test "refuses a target outside every member worktree", %{view: view, tmp_dir: tmp_dir} do
      outside = Path.join(tmp_dir, "outside.ex")
      File.write!(outside, "x")

      assert {:error, message} = Shared.validate_file_scope(outside, "./", view)
      assert message =~ "only write inside the member repositories"
      assert message =~ outside
    end

    test "refuses a lexical child of a member worktree that escapes through a symlink", %{
      member_a: member_a,
      view: view,
      tmp_dir: tmp_dir
    } do
      linked = Path.join(tmp_dir, "linked_project")
      File.mkdir_p!(linked)
      File.ln_s!(linked, Path.join(member_a, "escape"))

      assert {:error, message} =
               Shared.validate_file_scope(Path.join([member_a, "escape", "app.ex"]), "./", view)

      assert message =~ "only write inside the member repositories"
      assert message =~ "RESOLVE"
    end

    test "a workspace agent with no usable worktree root can write nothing", %{view: view} do
      Process.put(:member_worktrees, %{"a" => nil})

      assert {:error, message} = Shared.validate_file_scope(Path.join(view, "app.ex"), "./", view)
      assert message =~ "no member worktree is mapped to this agent"
    end

    test "an absent marker keeps the ordinary node-scope rules", %{view: view} do
      Process.delete(:member_worktrees)
      File.mkdir_p!(Path.join(view, "lib"))

      assert Shared.validate_file_scope(Path.join([view, "lib", "app.ex"]), "./lib", view) == :ok

      assert {:error, _message} =
               Shared.validate_file_scope(Path.join(view, "other.ex"), "./lib", view)
    end
  end

  describe "validate_workspace_context_scope/4" do
    setup %{tmp_dir: tmp_dir} do
      context_root = Path.join(tmp_dir, "workspace")
      File.mkdir_p!(context_root)

      Process.put(:workspace_context_root, context_root)
      on_exit(fn -> Process.delete(:workspace_context_root) end)

      %{context_root: context_root}
    end

    test "allows a target inside the workspace context root", %{context_root: context_root} do
      assert Shared.validate_workspace_context_scope(
               Path.join(context_root, "CONTEXT.md"),
               ".",
               &Shared.format_context_scope_error/2
             ) == :ok
    end

    test "refuses a target outside the workspace context root", %{
      context_root: context_root,
      tmp_dir: tmp_dir
    } do
      outside = Path.join(tmp_dir, "elsewhere")
      File.mkdir_p!(outside)

      assert {:error, message} =
               Shared.validate_workspace_context_scope(
                 Path.join(outside, "CONTEXT.md"),
                 ".",
                 &Shared.format_context_scope_error/2
               )

      assert message =~ "workspace's own context"
      assert message =~ context_root
    end

    test "refuses a symlinked member path inside the context root", %{
      context_root: context_root,
      tmp_dir: tmp_dir
    } do
      member = Path.join(tmp_dir, "member_repo")
      File.mkdir_p!(member)
      File.ln_s!(member, Path.join(context_root, "member"))

      assert {:error, message} =
               Shared.validate_workspace_context_scope(
                 Path.join([context_root, "member", "CONTEXT.md"]),
                 ".",
                 &Shared.format_context_scope_error/2
               )

      assert message =~ context_root
    end

    test "delegates to validate_file_scope/4 when no anchor is installed", %{tmp_dir: tmp_dir} do
      Process.delete(:workspace_context_root)
      repo = Path.join(tmp_dir, "repo")
      File.mkdir_p!(Path.join(repo, "lib"))

      on_exit(fn -> Process.delete(:workspace_context_root) end)

      assert Shared.validate_workspace_context_scope(
               Path.join([repo, "lib", "CONTEXT.md"]),
               "./lib",
               &Shared.format_context_scope_error/2,
               repo
             ) == :ok

      assert {:error, message} =
               Shared.validate_workspace_context_scope(
                 Path.join([repo, "other", "CONTEXT.md"]),
                 "./lib",
                 &Shared.format_context_scope_error/2,
                 repo
               )

      assert message =~ "outside your scope"
    end
  end
end
