defmodule EvoDash.ConnectCLITest.StubStore do
  @moduledoc false
  # A per-account stub of the pieces of `EvoGit.Auth.ChatGPT.Store` the ChatGPT
  # provider uses (the flow's five-function contract plus the read-only and the
  # mutating commands). The account alias keys `:persistent_term`, so concurrent
  # async tests never share state, no credential file is read and no config
  # directory is touched.

  def path(account), do: {:ok, "/nonexistent/genesis-stub/#{account}.json"}

  def host_id, do: {:ok, "urn:uuid:stub-host"}

  def registration(account), do: config(account, :registration, {:error, :no_credentials})

  def install(account, record) do
    notify(account, {:stub_install, account, record})
    config(account, :install, {:ok, []})
  end

  def status(account) do
    status = config(account, :status, {:ok, %{account_id: account, models: []}})
    notify(account, {:stub_status, account, status})
    status
  end

  def models(account) do
    models = config(account, :models, {:ok, []})
    notify(account, {:stub_models, account, models})
    models
  end

  def logout(account) do
    notify(account, {:stub_logout, account})
    config(account, :logout, :ok)
  end

  def import_file(account, protected_path) do
    notify(account, {:stub_import_file, account, protected_path})
    config(account, :import_file, {:ok, []})
  end

  def put(account, config), do: :persistent_term.put({__MODULE__, account}, config)

  def erase(account), do: :persistent_term.erase({__MODULE__, account})

  defp config(account, key, default \\ nil) do
    case :persistent_term.get({__MODULE__, account}, :missing) do
      :missing -> default
      config -> Map.get(config, key, default)
    end
  end

  defp notify(account, message) do
    case config(account, :test) do
      pid when is_pid(pid) -> send(pid, message)
      _other -> :ok
    end
  end
end

defmodule EvoDash.ConnectCLITest.StubAuth do
  @moduledoc false
  # A per-PROCESS stub of the two `EvoGit.Auth` functions the claude provider
  # calls, keyed by the calling process and by its `$callers` so a spawned
  # worker still finds the config. `credential_status/2` reports what the test
  # put and `ensure_credentials/2` reports the import outcome — the real home
  # directory, the real credential file and the network are never touched — and
  # every call is announced to the test pid, so a test can assert a call
  # happened or did NOT happen.

  def credential_status(provider, opts), do: reply(:credential_status, provider, opts)

  def ensure_credentials(provider, opts), do: reply(:ensure_credentials, provider, opts)

  def put(pid \\ self(), config), do: :persistent_term.put({__MODULE__, pid}, config)

  def erase(pid \\ self()), do: :persistent_term.erase({__MODULE__, pid})

  defp reply(function, provider, opts) do
    config = config()
    notify(config, {function, provider, opts})
    Map.get(config, function, {:error, :no_credentials})
  end

  defp config do
    Enum.find_value([self() | Process.get(:"$callers", [])], %{}, fn pid ->
      case :persistent_term.get({__MODULE__, pid}, :missing) do
        :missing -> nil
        config -> config
      end
    end)
  end

  defp notify(config, message) do
    case Map.get(config, :test) do
      pid when is_pid(pid) -> send(pid, message)
      _other -> :ok
    end
  end
end

defmodule EvoDash.ConnectCLITest do
  # async: true — every test uses its OWN account alias (the store stub's key)
  # or its own auth stub (keyed by the test process), its own loopback port,
  # and passes both stubs through `run/2`'s call-time options; no BEAM-global
  # state (env var, app env, table) is mutated.
  use ExUnit.Case, async: true

  alias EvoDash.ConnectCLI
  alias EvoDash.ConnectCLITest.{StubAuth, StubStore}

  # The CLI drives a supervised loopback flow from its OWN process, so its
  # 5 s / 10 s literals are latency assumptions, not correctness bounds: the
  # shared host swings 10-30x under load (see test/CONTEXT.md).
  @async_wait_budget_ms 30_000

  setup do
    _ = Application.ensure_all_started(:req)
    account = unique_account("work")
    StubStore.put(account, %{test: self()})
    StubAuth.put(self(), %{test: self()})
    on_exit(fn -> StubStore.erase(account) end)
    %{account: account}
  end

  describe "the provider roster" do
    test "lists both providers with their credential status, then the usage", %{account: account} do
      StubStore.put(account, %{
        test: self(),
        status: {:ok, %{account_id: "work-label", models: []}}
      })

      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:ok, %{expires: nil, account_id: nil}}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run([], store: StubStore, auth: StubAuth, account: account)
        end)

      assert printed =~ "Connectable providers:"
      assert printed =~ "  chatgpt  Connected as work-label."
      assert printed =~ "  claude   Connected via the Claude Code CLI credentials."
      assert_receive {:stub_status, ^account, {:ok, %{account_id: "work-label"}}}
      assert_receive {:credential_status, :anthropic, []}

      assert printed =~
               "Usage: genesis connect                          List connectable providers and their credential status."

      assert printed =~
               "       genesis connect chatgpt [login|status|models|logout|import FILE] [--account NAME] [--port PORT]"

      assert printed =~ "       genesis connect claude [import|status]"
    end

    test "a provider without a stored credential reads as not connected", %{account: account} do
      StubStore.put(account, %{test: self(), status: {:error, :no_credentials}})

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run([], store: StubStore, auth: StubAuth, account: account)
        end)

      assert printed =~ "  chatgpt  Not connected."
      assert printed =~ "  claude   Not connected (no Claude Code CLI credentials found)."
    end
  end

  describe "top-level dispatch" do
    test "help prints the usage without listing providers" do
      for args <- [["help"], ["-h"], ["--help"]] do
        printed = ExUnit.CaptureIO.capture_io(fn -> assert :ok = ConnectCLI.run(args) end)
        assert printed =~ "Usage: genesis connect"
        refute printed =~ "Connectable providers:"
      end
    end

    test "a leading help flag wins over the words that follow it" do
      for args <- [["help", "chatgpt"], ["-h", "chatgpt"], ["--help", "claude", "import"]] do
        printed = ExUnit.CaptureIO.capture_io(fn -> assert :ok = ConnectCLI.run(args) end)
        assert printed =~ "Usage: genesis connect"
        refute printed =~ "Connectable providers:"
      end

      {result, printed} = ExUnit.CaptureIO.with_io(fn -> ConnectCLI.run(["help", "chatgpt"]) end)

      assert printed =~ "Usage: genesis connect"
      assert result == :ok
      refute match?({:error, {:unknown_provider, _}}, result)
    end

    test "an unknown provider prints the usage and returns the typed error" do
      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert ConnectCLI.run(["openai"]) == {:error, {:unknown_provider, "openai"}}
        end)

      assert printed =~ "Usage: genesis connect"
    end

    test "render_error/1 renders the managed-file remedy and inspects anything else" do
      remedy = ConnectCLI.render_error({:managed_file_unwritable, :erofs})
      assert remedy =~ "could not write its managed OAuth file"
      assert remedy =~ "read-only file system (:erofs)"
      assert ConnectCLI.render_error(:no_credentials) == ":no_credentials"
      assert ConnectCLI.render_error({:error, :unknown_flow}) == "{:error, :unknown_flow}"
    end
  end

  describe "chatgpt login" do
    test "a bare provider runs login end to end and prints the URL and the outcome", %{
      account: account
    } do
      port = free_port()

      StubStore.put(account, %{
        test: self(),
        status:
          {:ok, %{account_id: account, models: [%{"slug" => "gpt-5", "display_name" => "GPT-5"}]}}
      })

      test = self()

      exchange = fn attempt, params ->
        send(test, {:cli_stub_exchange, attempt, params})
        {:ok, %{"access_token" => "stub-access", "code" => params["code"]}}
      end

      {:ok, device} = StringIO.open("")

      start_cli(device, ["--account", account, "--port", Integer.to_string(port)],
        store: StubStore,
        exchange: exchange
      )

      # The printed URL is the only place the browser-facing attempt identity is
      # published, so the test waits for it before it can call back.
      url = wait_for(fn -> url_in(output(device)) end)
      assert url =~ "https://auth.openai.com/api/accounts/authorize?"
      assert url =~ "redirect_uri=http%3A%2F%2F127.0.0.1%3A#{port}%2Fauth%2Fcallback"

      state = state_from_url(url)

      {status, _headers, body} =
        http_request(port, "/auth/callback?state=#{URI.encode_www_form(state)}&code=abc")

      assert status == 200
      assert body =~ "ChatGPT connected"

      assert_receive {:stub_install, ^account, record}, @async_wait_budget_ms
      assert record["code"] == "abc"

      assert_receive {:cli_result, :ok}, @async_wait_budget_ms

      printed = output(device)
      assert printed =~ "Waiting for ChatGPT authorization."
      assert printed =~ "Connected ChatGPT account #{account}."
      assert printed =~ "gpt-5\tGPT-5"
    end

    test "a pasted code completes the login without the browser callback", %{account: account} do
      port = free_port()

      StubStore.put(account, %{
        test: self(),
        status:
          {:ok, %{account_id: account, models: [%{"slug" => "gpt-5", "display_name" => "GPT-5"}]}}
      })

      test = self()

      exchange = fn attempt, params ->
        send(test, {:cli_stub_exchange, attempt, params})
        {:ok, %{"access_token" => "stub-access", "code" => params["code"]}}
      end

      # The stdin reader calls `IO.gets(:stdio, "")`, which reads from the group
      # leader, so the device's own input IS the user pasting the line and
      # pressing Enter.
      {:ok, device} = StringIO.open("pasted-code-123\n")

      start_cli(device, ["login", "--account", account, "--port", Integer.to_string(port)],
        store: StubStore,
        exchange: exchange
      )

      assert_receive {:cli_stub_exchange, attempt, params}, @async_wait_budget_ms
      assert params["code"] == "pasted-code-123"
      # The paste completed the SAME attempt the printed URL was minted for.
      assert attempt.state == state_from_url(wait_for(fn -> url_in(output(device)) end))

      assert_receive {:stub_install, ^account, record}, @async_wait_budget_ms
      assert record["code"] == "pasted-code-123"

      assert_receive {:cli_result, :ok}, @async_wait_budget_ms

      printed = output(device)
      assert printed =~ "paste the address it redirected to"
      refute printed =~ "No local listener is open on this machine"
      assert printed =~ "Checking the pasted sign-in..."
      assert printed =~ "Connected ChatGPT account #{account}."
      assert printed =~ "gpt-5\tGPT-5"
    end

    test "a rejected paste keeps the attempt open and a later paste completes it", %{
      account: account
    } do
      port = free_port()

      StubStore.put(account, %{
        test: self(),
        status: {:ok, %{account_id: account, models: []}}
      })

      test = self()

      exchange = fn _attempt, params ->
        send(test, {:cli_stub_exchange, params})
        {:ok, %{"access_token" => "stub-access"}}
      end

      # First a redirect URL carrying a FOREIGN state, then prose that holds no
      # code at all, then the real retry: only the third line can complete the
      # sign-in, so the first two must leave the attempt pending.
      pasted = """
      http://127.0.0.1:1455/auth/callback?state=another-sign-in&code=stale-code
      this is not a redirect or a code
      retried-code-456
      """

      {:ok, device} = StringIO.open(pasted)

      start_cli(device, ["login", "--account", account, "--port", Integer.to_string(port)],
        store: StubStore,
        exchange: exchange
      )

      assert_receive {:cli_stub_exchange, %{"code" => "retried-code-456"}}, @async_wait_budget_ms
      refute_receive {:cli_stub_exchange, _params}, 200

      assert_receive {:stub_install, ^account, record}, @async_wait_budget_ms
      assert record["access_token"] == "stub-access"

      assert_receive {:cli_result, :ok}, @async_wait_budget_ms

      printed = output(device)
      assert printed =~ "That link does not belong to this sign-in."
      assert printed =~ "That text carries no sign-in code."
      assert printed =~ "Connected ChatGPT account #{account}."
    end

    test "login without any stdin input still completes through the loopback callback", %{
      account: account
    } do
      port = free_port()

      StubStore.put(account, %{test: self(), status: {:ok, %{account_id: account, models: []}}})

      test = self()

      exchange = fn _attempt, params ->
        send(test, {:cli_stub_exchange, params})
        {:ok, %{"access_token" => "stub-access"}}
      end

      # A non-interactive run: the reader sees `:eof` at once, exits, and the
      # command must still wait for the browser instead of crashing or spinning.
      {:ok, device} = StringIO.open("")

      start_cli(device, ["login", "--account", account, "--port", Integer.to_string(port)],
        store: StubStore,
        exchange: exchange
      )

      url = wait_for(fn -> url_in(output(device)) end)
      state = state_from_url(url)

      {status, _headers, _body} =
        http_request(port, "/auth/callback?state=#{URI.encode_www_form(state)}&code=abc")

      assert status == 200

      assert_receive {:stub_install, ^account, _record}, @async_wait_budget_ms
      assert_receive {:cli_result, :ok}, @async_wait_budget_ms

      assert output(device) =~ "Connected ChatGPT account #{account}."
    end

    test "an attempt that cannot bind a listener prints the manual hint and completes from a paste",
         %{account: account} do
      {port, occupied} = occupied_port()
      on_exit(fn -> :ok = :gen_tcp.close(occupied) end)

      StubStore.put(account, %{test: self(), status: {:ok, %{account_id: account, models: []}}})

      test = self()

      exchange = fn _attempt, params ->
        send(test, {:cli_stub_exchange, params})
        {:ok, %{"access_token" => "stub-access"}}
      end

      {:ok, device} = StringIO.open("manual-code-789\n")

      start_cli(device, ["login", "--account", account, "--port", Integer.to_string(port)],
        store: StubStore,
        exchange: exchange
      )

      assert_receive {:cli_stub_exchange, %{"code" => "manual-code-789"}}, @async_wait_budget_ms
      assert_receive {:cli_result, :ok}, @async_wait_budget_ms

      printed = output(device)
      assert printed =~ "No local listener is open on this machine"
      assert printed =~ "Connected ChatGPT account #{account}."
    end
  end

  describe "chatgpt credential commands" do
    test "status reads through the injected store", %{account: account} do
      StubStore.put(account, %{
        test: self(),
        status:
          {:ok,
           %{account_id: "work-label", models: [%{"slug" => "gpt-5", "display_name" => "GPT-5"}]}}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok =
                   ConnectCLI.run(["chatgpt", "status", "--account", account], store: StubStore)
        end)

      assert printed =~ "Connected as work-label."
      assert printed =~ "gpt-5\tGPT-5"
      assert_receive {:stub_status, ^account, {:ok, %{account_id: "work-label"}}}
    end

    test "models lists what the store knows", %{account: account} do
      StubStore.put(account, %{
        test: self(),
        models: {:ok, [%{"slug" => "gpt-5", "display_name" => "GPT-5"}]}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok =
                   ConnectCLI.run(["chatgpt", "models", "--account", account], store: StubStore)
        end)

      assert printed == "gpt-5\tGPT-5\n"
      assert_receive {:stub_models, ^account, {:ok, _models}}
    end

    test "logout disconnects the account", %{account: account} do
      StubStore.put(account, %{test: self(), logout: :ok})

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok =
                   ConnectCLI.run(["chatgpt", "logout", "--account", account], store: StubStore)
        end)

      assert printed == "Disconnected ChatGPT account #{account}.\n"
      assert_receive {:stub_logout, ^account}
    end

    test "import FILE imports a protected credential file", %{account: account} do
      StubStore.put(account, %{
        test: self(),
        import_file: {:ok, [%{"slug" => "gpt-5", "display_name" => "GPT-5"}]}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok =
                   ConnectCLI.run(
                     ["chatgpt", "import", "/nonexistent/protected.json", "--account", account],
                     store: StubStore
                   )
        end)

      assert printed == "Imported ChatGPT account #{account}.\ngpt-5\tGPT-5\n"
      assert_receive {:stub_import_file, ^account, "/nonexistent/protected.json"}
    end

    test "a store failure is propagated, never swallowed", %{account: account} do
      StubStore.put(account, %{test: self(), status: {:error, :no_credentials}})

      assert ConnectCLI.run(["chatgpt", "status", "--account", account], store: StubStore) ==
               {:error, :no_credentials}
    end

    test "a failed import is propagated, never swallowed", %{account: account} do
      StubStore.put(account, %{test: self(), import_file: {:error, :invalid_credentials}})

      assert ConnectCLI.run(
               ["chatgpt", "import", "/nonexistent/file.json", "--account", account],
               store: StubStore
             ) == {:error, :invalid_credentials}
    end

    test "a malformed option line prints the chatgpt usage and returns :invalid_command" do
      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert ConnectCLI.run(["chatgpt", "status", "--port", "not-a-port"]) ==
                   {:error, :invalid_command}
        end)

      assert printed =~ "Usage: genesis connect chatgpt <login|status|models|logout|import FILE>"
    end

    test "help, -h, --help and an unknown command all print the chatgpt usage", %{
      account: account
    } do
      for args <- [["help"], ["-h"], ["--help"], ["bogus"]] do
        printed =
          ExUnit.CaptureIO.capture_io(fn ->
            assert :ok = ConnectCLI.run(["chatgpt" | args], account: account)
          end)

        assert printed =~
                 "Usage: genesis connect chatgpt <login|status|models|logout|import FILE>"

        assert printed =~ "Login listens on 127.0.0.1:1455."
      end
    end
  end

  describe "claude" do
    test "the default action imports, and connect/import are the same action" do
      for args <- [["claude"], ["claude", "import"], ["claude", "connect"]] do
        StubAuth.put(self(), %{
          test: self(),
          credential_status: {:error, :no_credentials},
          ensure_credentials: :ok
        })

        printed =
          ExUnit.CaptureIO.capture_io(fn -> assert :ok = ConnectCLI.run(args, auth: StubAuth) end)

        assert printed == "Connected Claude (Anthropic) via the Claude Code CLI credentials.\n"
        assert_receive {:credential_status, :anthropic, []}
        assert_receive {:ensure_credentials, :anthropic, []}
      end
    end

    test "an already available credential is reported instead of re-imported" do
      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:ok, %{expires: nil, account_id: nil}}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run(["claude"], auth: StubAuth)
        end)

      assert printed ==
               "Claude (Anthropic) credentials are already available; nothing to import.\n"

      refute_receive {:ensure_credentials, _, _}, 50
    end

    test "a vendor login that does not exist yet is guidance, not an error" do
      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:error, :no_credentials},
        ensure_credentials: {:error, :no_credentials}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run(["claude"], auth: StubAuth)
        end)

      assert printed =~ "Run `claude` once and log in"
      assert printed =~ "`claude setup-token`"
      assert printed =~ "CLAUDE_CODE_OAUTH_TOKEN"

      assert printed =~
               "Then run `genesis connect claude` — it imports that credential into Genesis."

      refute printed =~ "Connected Claude (Anthropic)"
    end

    test "any other credential failure is returned for rendering, never swallowed" do
      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:error, :no_credentials},
        ensure_credentials: {:error, {:managed_file_unwritable, :erofs}}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert ConnectCLI.run(["claude"], auth: StubAuth) ==
                   {:error, {:managed_file_unwritable, :erofs}}
        end)

      assert printed == ""
    end

    test "status reports the stored credential without importing" do
      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:ok, %{expires: nil, account_id: nil}}
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run(["claude", "status"], auth: StubAuth)
        end)

      assert printed == "Claude (Anthropic): Connected via the Claude Code CLI credentials.\n"
      refute_receive {:ensure_credentials, _, _}, 50
    end

    test "status explains the missing vendor login" do
      StubAuth.put(self(), %{test: self(), credential_status: {:error, :no_credentials}})

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run(["claude", "status"], auth: StubAuth)
        end)

      assert printed =~
               "Claude (Anthropic): Not connected (no Claude Code CLI credentials found)."

      assert printed =~ "Run `claude` once and log in"
    end

    test "anthropic is an alias for claude" do
      StubAuth.put(self(), %{
        test: self(),
        credential_status: {:error, :no_credentials},
        ensure_credentials: :ok
      })

      printed =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = ConnectCLI.run(["anthropic"], auth: StubAuth)
        end)

      assert printed =~ "Connected Claude (Anthropic) via the Claude Code CLI credentials."
      assert_receive {:ensure_credentials, :anthropic, []}
    end

    test "help, -h, --help and an unknown command print the claude usage" do
      for args <- [
            ["claude", "help"],
            ["claude", "-h"],
            ["claude", "--help"],
            ["claude", "bogus"]
          ] do
        printed = ExUnit.CaptureIO.capture_io(fn -> assert :ok = ConnectCLI.run(args) end)
        assert printed =~ "Usage: genesis connect claude <import|status>"
        assert printed =~ "`claude setup-token`"
      end
    end
  end

  defp start_cli(device, args, opts) do
    test = self()

    pid =
      spawn_link(fn ->
        Process.group_leader(self(), device)
        result = ConnectCLI.run(["chatgpt" | args], opts)
        send(test, {:cli_result, result})
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp output(device), do: device |> StringIO.contents() |> elem(1)

  defp url_in(printed) do
    case Regex.run(~r{https://auth\.openai\.com/api/accounts/authorize\?\S+}, printed) do
      [url] -> url
      nil -> nil
    end
  end

  defp state_from_url(url) do
    url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  # A port that is already taken: the flow cannot bind its loopback listener
  # there, so it degrades to `mode: :manual` — the remote-host shape.
  defp occupied_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)
    {port, socket}
  end

  defp http_request(port, path) do
    {:ok, response} =
      Req.request(
        method: :get,
        url: "http://127.0.0.1:#{port}#{path}",
        retry: false,
        receive_timeout: 5_000
      )

    {response.status, response.headers, response.body}
  end

  defp unique_account(prefix) do
    "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
  end

  defp wait_for(fun, timeout \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for(fun, deadline)
  end

  defp do_wait_for(fun, deadline) do
    case fun.() do
      value when value not in [nil, false] ->
        value

      _unset ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("wait_for/2 did not produce a value within its budget")
        else
          receive do
          after
            10 -> do_wait_for(fun, deadline)
          end
        end
    end
  end
end
