defmodule NicelyBot.Discord.GatewayTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias NicelyBot.Discord.Gateway

  defmodule FakeGateway do
    @moduledoc false
    @behaviour WebSock

    @impl WebSock
    def init({test_pid, path, query}) do
      send(test_pid, {:connected, self(), path, query})
      {:ok, test_pid}
    end

    @impl WebSock
    def handle_in({frame, [opcode: :binary]}, test_pid) do
      send(test_pid, {:command, :erlang.binary_to_term(frame)})
      {:ok, test_pid}
    end

    @impl WebSock
    def handle_info({:push, packet}, test_pid) do
      {:push, {:binary, :erlang.term_to_binary(packet)}, test_pid}
    end

    def handle_info({:close, code}, test_pid), do: {:stop, :normal, code, test_pid}

    @impl WebSock
    def terminate(_reason, _state), do: :ok
  end

  defmodule FakeGatewayPlug do
    @moduledoc false
    def init(test_pid), do: test_pid

    # Upgrade every request to a websocket handled by FakeGateway.
    def call(conn, test_pid) do
      WebSockAdapter.upgrade(
        conn,
        FakeGateway,
        {test_pid, conn.request_path, conn.query_string},
        []
      )
    end
  end

  setup do
    server =
      start_supervised!(
        {Bandit, plug: {FakeGatewayPlug, self()}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{url: "ws://localhost:#{port}"}
  end

  defp start_gateway(url, opts \\ []) do
    opts =
      [token: "secret", url: url, consumer: self(), backoff: 10, invalid_session_delay: 1..1]
      |> Keyword.merge(opts)

    start_supervised!({Gateway, opts})
  end

  defp hello(socket, interval \\ 60_000) do
    send(socket, {:push, %{"op" => 10, "d" => %{"heartbeat_interval" => interval}}})
  end

  defp dispatch(socket, type, seq, data) do
    send(socket, {:push, %{"op" => 0, "t" => type, "s" => seq, "d" => data}})
  end

  # Connects, identifies and becomes ready with session "abc" at sequence 1.
  defp ready_gateway(url, interval \\ 60_000) do
    start_gateway(url)
    become_ready(url, interval)
  end

  defp become_ready(url, interval) do
    assert_receive {:connected, socket, _path, _query}
    hello(socket, interval)
    assert_receive {:command, %{"op" => 2}}

    dispatch(socket, :READY, 1, %{
      "session_id" => "abc",
      "resume_gateway_url" => url <> "/resume"
    })

    assert_receive {:"$gen_cast", {:discord_event, :READY, _, 0}}
    socket
  end

  test "connects with the gateway version and ETF encoding, then identifies", %{url: url} do
    start_gateway(url)

    assert_receive {:connected, socket, "/", query}
    assert URI.decode_query(query) == %{"v" => "10", "encoding" => "etf"}

    hello(socket)

    assert_receive {:command, %{"op" => 2, "d" => identify}}
    assert identify["token"] == "secret"
    assert identify["shard"] == [0, 1]
    assert identify["compress"] == false
    assert identify["properties"]["browser"] == "NicelyBot"

    # guilds, guild messages, guild message reactions, direct messages, message content
    assert identify["intents"] == 1 + 512 + 1024 + 4096 + 32_768
  end

  test "forwards dispatched events to the consumer with atom keys", %{url: url} do
    socket = ready_gateway(url)

    dispatch(socket, :MESSAGE_CREATE, 2, %{
      "channel_id" => 42,
      "content" => "-p cats",
      "author" => %{"username" => "jo"},
      "mentions" => [%{"id" => 7}]
    })

    assert_receive {:"$gen_cast", {:discord_event, :MESSAGE_CREATE, data, 0}}

    assert data == %{
             channel_id: 42,
             content: "-p cats",
             author: %{username: "jo"},
             mentions: [%{id: 7}]
           }
  end

  test "heartbeats with the last sequence number", %{url: url} do
    socket = ready_gateway(url, 20)

    assert_receive {:command, %{"op" => 1, "d" => 1}}
    send(socket, {:push, %{"op" => 11}})
    dispatch(socket, :TYPING_START, 5, %{})
    assert_receive {:command, %{"op" => 1, "d" => 5}}
  end

  test "answers a heartbeat request immediately", %{url: url} do
    socket = ready_gateway(url)

    send(socket, {:push, %{"op" => 1}})
    assert_receive {:command, %{"op" => 1, "d" => 1}}
  end

  test "reconnects and resumes when heartbeats are not acknowledged", %{url: url} do
    log =
      capture_log(fn ->
        ready_gateway(url, 20)
        assert_receive {:command, %{"op" => 1}}

        # No ack is sent, so the next heartbeat tick drops the connection.
        # The session is resumed on the url Discord gave with READY.
        assert_receive {:connected, socket, "/resume/", query}, 1_000
        assert URI.decode_query(query) == %{"v" => "10", "encoding" => "etf"}
        hello(socket)

        assert_receive {:command, %{"op" => 6, "d" => resume}}
        assert resume == %{"token" => "secret", "session_id" => "abc", "seq" => 1}
      end)

    assert log =~ "heartbeat timeout"
  end

  test "reconnects and resumes when Discord asks for a reconnect", %{url: url} do
    capture_log(fn ->
      socket = ready_gateway(url)
      send(socket, {:push, %{"op" => 7}})

      assert_receive {:connected, socket, _path, _query}, 1_000
      hello(socket)
      assert_receive {:command, %{"op" => 6, "d" => %{"session_id" => "abc"}}}
    end)
  end

  test "resumes a session Discord reports as resumable", %{url: url} do
    capture_log(fn ->
      socket = ready_gateway(url)
      send(socket, {:push, %{"op" => 9, "d" => true}})

      assert_receive {:command, %{"op" => 6, "d" => %{"session_id" => "abc", "seq" => 1}}}
    end)
  end

  test "identifies again when the session cannot be resumed", %{url: url} do
    capture_log(fn ->
      socket = ready_gateway(url)
      send(socket, {:push, %{"op" => 9, "d" => false}})

      assert_receive {:command, %{"op" => 2, "d" => %{"token" => "secret"}}}
    end)
  end

  test "starts a new session after a close code that invalidates it", %{url: url} do
    capture_log(fn ->
      socket = ready_gateway(url)
      send(socket, {:close, 4009})

      assert_receive {:connected, socket, "/", _query}, 1_000
      hello(socket)
      assert_receive {:command, %{"op" => 2}}
    end)
  end

  test "carries on without privileged intents when Discord disallows them", %{url: url} do
    log =
      capture_log(fn ->
        start_gateway(url)
        assert_receive {:connected, socket, _path, _query}
        hello(socket)
        assert_receive {:command, %{"op" => 2}}
        send(socket, {:close, 4014})

        assert_receive {:connected, socket, "/", _query}, 1_000
        hello(socket)
        assert_receive {:command, %{"op" => 2, "d" => %{"intents" => intents}}}
        assert intents == 1 + 512 + 1024 + 4096
      end)

    assert log =~ "developer portal"
  end

  test "treats disallowed intents as fatal when none of them are privileged", %{url: url} do
    capture_log(fn ->
      start_gateway(url, intents: [:guilds], fatal_backoff: 300)
      assert_receive {:connected, socket, _path, _query}
      send(socket, {:close, 4014})

      refute_receive {:connected, _socket, _path, _query}, 200
      assert_receive {:connected, _socket, _path, _query}, 1_000
    end)
  end

  test "waits the long backoff after a fatal close code", %{url: url} do
    log =
      capture_log(fn ->
        start_gateway(url, fatal_backoff: 300)
        assert_receive {:connected, socket, _path, _query}
        send(socket, {:close, 4004})

        refute_receive {:connected, _socket, _path, _query}, 200
        assert_receive {:connected, _socket, _path, _query}, 1_000
      end)

    assert log =~ "4004"
    refute log =~ "secret"
  end

  test "keeps retrying when the gateway is unreachable at start" do
    capture_log(fn ->
      pid = start_gateway("ws://localhost:1")
      Process.sleep(50)
      assert Process.alive?(pid)
    end)
  end
end
