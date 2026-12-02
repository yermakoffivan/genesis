# Explicitly required by suites that need both mounted Workbench roots.
defmodule EvoDashWeb.WorkbenchTestClient do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised: 1]
  import Phoenix.ConnTest, only: [html_response: 2]

  alias EvoDashWeb.Endpoint
  alias EvoDashWeb.WorkbenchShell.Scope
  alias Phoenix.LiveView.Channel
  alias Phoenix.LiveViewTest.Diff
  alias Phoenix.Socket.{Message, Reply}

  @timeout 30_000
  @poll_interval 2

  # LiveViewTest connects only the routed root. Use the actual HTTP-rendered
  # siblings over a single transport, as the browser does.
  def mount(conn, path, connect_params \\ %{}) do
    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Phoenix.ConnTest.dispatch(Endpoint, :get, path, nil)

    document = conn |> html_response(200) |> Floki.parse_document!()

    transport = %Phoenix.Socket{
      endpoint: Endpoint,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer,
      private: %{connect_info: %{session: Plug.Conn.get_session(conn)}}
    }

    page =
      join_root(transport, document, "[data-phx-main][data-phx-session]", %{
        "url" => Endpoint.url() <> path,
        "params" => Map.put(connect_params, "_mounts", 0)
      })

    shell = join_root(transport, document, "#workbench-shell[data-phx-session]", %{})
    {page, shell}
  end

  defp join_root(transport, document, selector, extra) do
    assert [root] = Floki.find(document, selector)
    assert [id] = Floki.attribute(root, "id")
    assert [session] = Floki.attribute(root, "data-phx-session")
    assert [static] = Floki.attribute(root, "data-phx-static")

    topic = "lv:#{id}"

    payload =
      Map.merge(%{"session" => session, "static" => static, "params" => %{"_mounts" => 0}}, extra)

    join = %Message{event: "phx_join", topic: topic, ref: "join-#{id}", payload: payload}
    starter = fn _, _, spec -> start_supervised(%{spec | id: topic, restart: :temporary}) end

    assert {:ok, %{rendered: diff}, pid} =
             Phoenix.Channel.Server.join(transport, Channel, join, starter: starter)

    # The test process owns each root and its diff accumulator for its lifetime.
    merge_diff(pid, diff)
    %{pid: pid, topic: topic}
  end

  def bind_shell(page, shell) do
    assert [token] =
             page
             |> render()
             |> Floki.parse_fragment!()
             |> Floki.attribute("#workbench-page", "data-workbench-shell-scope")

    transport = self()
    assert {:ok, owner, revision, scope} = Scope.verify(token, transport)
    assert owner == page.pid
    event(shell, "workbench_scope", %{"token" => token}, "hook")

    description = "#{shell.topic} to bind page revision #{revision}"
    deadline = deadline()

    wait_for(
      description,
      fn timeout ->
        state = :sys.get_state(shell.pid, timeout)

        match?(
          %{active_binding: {^revision, {^transport, _}, ^scope}, pending_binding: nil},
          state.socket.assigns
        )
      end,
      deadline
    )

    drain_diffs(shell, deadline)
  end

  def event(root, name, value \\ %{}, type \\ "click") do
    value = if type == "form", do: URI.encode_query(value), else: value
    request(root, "event", %{"type" => type, "event" => name, "value" => value})
  end

  def request(%{pid: pid, topic: topic} = root, event, payload) do
    ref = Integer.to_string(System.unique_integer([:positive]))
    monitor = Process.monitor(pid)
    send(pid, %Message{topic: topic, event: event, ref: ref, payload: payload})

    try do
      await_reply(root, ref, monitor, deadline())
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp await_reply(%{pid: pid, topic: topic} = root, ref, monitor, deadline) do
    failure = "#{topic} did not acknowledge request #{ref}"
    timeout = remaining!(deadline, failure)

    receive do
      %Message{topic: ^topic, event: "diff", payload: diff} ->
        merge_diff(pid, diff)
        await_reply(root, ref, monitor, deadline)

      %Reply{topic: ^topic, ref: ^ref, status: status, payload: payload} ->
        assert status == :ok, "Request #{ref} to #{topic} failed: #{inspect(payload)}"
        refute payload[:link_redirect]
        if diff = payload[:diff], do: merge_diff(pid, diff)
        payload

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        flunk("#{topic} exited during request #{ref}: #{inspect(reason)}")
    after
      timeout -> flunk(failure)
    end
  end

  # Read the latest merged snapshot without folding in queued async renders.
  def html(%{pid: pid}) do
    Process.get({__MODULE__, pid}) |> Phoenix.LiveView.Diff.to_iodata() |> IO.iodata_to_binary()
  end

  # The channel sends outstanding diffs before replying to the state barrier.
  def render(%{pid: pid} = root) do
    deadline = deadline()
    :sys.get_state(pid, @timeout)
    drain_diffs(root, deadline)
    html(root)
  end

  def await_html(root, description, matches?),
    do: await_html(root, description, matches?, deadline())

  defp await_html(%{pid: pid, topic: topic} = root, description, matches?, deadline) do
    snapshot = html(root)

    if matches?.(snapshot) do
      snapshot
    else
      failure = "#{topic} did not render #{description}"
      timeout = remaining!(deadline, failure)

      receive do
        %Message{topic: ^topic, event: "diff", payload: diff} ->
          merge_diff(pid, diff)
          await_html(root, description, matches?, deadline)
      after
        timeout -> flunk(failure)
      end
    end
  end

  defp merge_diff(pid, diff) do
    key = {__MODULE__, pid}
    Process.put(key, Diff.merge_diff(Process.get(key, %{}), diff))
  end

  defp drain_diffs(%{pid: pid, topic: topic} = root, deadline) do
    remaining!(deadline, "#{topic} did not drain its diffs")

    receive do
      %Message{topic: ^topic, event: "diff", payload: diff} ->
        merge_diff(pid, diff)
        drain_diffs(root, deadline)
    after
      0 -> :ok
    end
  end

  def wait_for(description, ready?), do: wait_for(description, fn _ -> ready?.() end, deadline())

  defp wait_for(description, ready?, deadline) do
    timeout = remaining!(deadline, "Timed out waiting for #{description}")

    if ready?.(timeout) do
      :ok
    else
      Process.sleep(min(@poll_interval, timeout))
      wait_for(description, ready?, deadline)
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @timeout

  defp remaining!(deadline, failure) do
    timeout = deadline - System.monotonic_time(:millisecond)
    if timeout <= 0, do: flunk(failure)
    timeout
  end
end
