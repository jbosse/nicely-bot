defmodule NicelyBot.Discord.Gateway do
  @moduledoc """
  Discord gateway (websocket) client.

  Speaks gateway v10 with ETF encoding. Keeps a single shard connected:
  identifies, heartbeats, resumes after a dropped connection and forwards
  every dispatched event to the consumer as

      GenServer.cast(consumer, {:discord_event, type, data, shard_id})

  where `type` is the event name as an atom (`:MESSAGE_CREATE`) and `data` is
  the payload with atom keys.

  ## Options

    * `:token` - the bot token (required)
    * `:url` - the gateway url, e.g. `wss://gateway.discord.gg` (required)
    * `:consumer` - pid or registered name that receives events (required)
    * `:name` - name to register the connection process under
    * `:intents` - list of intent names, defaults to `default_intents/0`

  ## Intents

  The bot asks for guild and direct messages, guild message reactions and the
  privileged message content intent (needed for the `-p` gif lookup). The
  message content intent has to be enabled for the application in the Discord
  developer portal. When it is not, Discord closes the connection with code
  4014; the client then logs an error and carries on without that intent, so
  slash commands keep working.
  """

  use WebSockex

  require Logger

  @gateway_version 10
  @shard [0, 1]
  @hello_timeout 20_000
  @max_backoff 30_000

  # Close codes after which Discord will never accept this connection again
  # (bad token, invalid shard/version/intents) until the configuration changes.
  # Retrying quickly would burn through the identify limit, so wait a long time.
  @fatal_close_codes [4004, 4010, 4011, 4012, 4013]

  # Close codes that invalidate the session, so the next connection must
  # identify instead of resume.
  @new_session_close_codes [4007, 4009]

  @disallowed_intents_close_code 4014

  @intent_bits %{
    guilds: 0,
    guild_messages: 9,
    guild_message_reactions: 10,
    direct_messages: 12,
    message_content: 15
  }
  @privileged_intents [:message_content]
  @default_intents [
    :guilds,
    :guild_messages,
    :guild_message_reactions,
    :direct_messages,
    :message_content
  ]

  defstruct [
    :token,
    :consumer,
    :url,
    :seq,
    :session_id,
    :resume_url,
    :heartbeat_interval,
    :heartbeat_timer,
    :hello_timer,
    intents: @default_intents,
    ack_pending: false,
    failures: 0,
    backoff: 1_000,
    fatal_backoff: :timer.minutes(5),
    invalid_session_delay: 1_000..5_000
  ]

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}
  end

  @doc "The intents requested when none are configured."
  def default_intents, do: @default_intents

  def start_link(opts) do
    state =
      struct!(
        __MODULE__,
        Keyword.take(opts, [
          :token,
          :consumer,
          :url,
          :intents,
          :backoff,
          :fatal_backoff,
          :invalid_session_delay
        ])
      )

    url = connect_url(Keyword.fetch!(opts, :url))

    # Connect in the background and keep retrying, so the rest of the
    # application starts even when Discord is unreachable.
    websockex_opts =
      [async: true, handle_initial_conn_failure: true] ++ Keyword.take(opts, [:name])

    WebSockex.start_link(url, __MODULE__, state, websockex_opts)
  end

  ## WebSockex callbacks

  @impl true
  def handle_connect(_conn, state) do
    Logger.info("Discord gateway connected")
    state = cancel_timers(state)
    timer = Process.send_after(self(), :hello_timeout, @hello_timeout)
    {:ok, %{state | hello_timer: timer, ack_pending: false}}
  end

  @impl true
  def handle_frame({:binary, frame}, state) do
    # Discord sends Erlang external term format. Keys arrive as binaries and
    # are turned into atoms, which is what the event handlers match on.
    packet = frame |> :erlang.binary_to_term() |> atomify()
    handle_packet(packet, track_sequence(state, packet))
  end

  def handle_frame(frame, state) do
    Logger.debug("Discord gateway ignored frame: #{inspect(frame)}")
    {:ok, state}
  end

  @impl true
  def handle_info(:heartbeat, %{ack_pending: true} = state) do
    # The previous heartbeat was never acknowledged: the connection is dead.
    {:close, {4000, "heartbeat timeout"}, state}
  end

  def handle_info(:heartbeat, state) do
    timer = Process.send_after(self(), :heartbeat, state.heartbeat_interval)
    state = %{state | heartbeat_timer: timer, ack_pending: true}
    {:reply, heartbeat(state), state}
  end

  def handle_info(:hello_timeout, state), do: {:close, {4000, "hello timeout"}, state}
  def handle_info(:identify, state), do: {:reply, identify(state), state}
  def handle_info(:resume, state), do: {:reply, resume(state), state}

  def handle_info(message, state) do
    Logger.debug("Discord gateway ignored message: #{inspect(message)}")
    {:ok, state}
  end

  @impl true
  def handle_disconnect(%{reason: {:remote, @disallowed_intents_close_code, _}} = status, state) do
    case state.intents -- @privileged_intents do
      intents when intents != state.intents ->
        Logger.error(
          "Discord gateway refused the privileged intents " <>
            "#{inspect(state.intents -- intents)}. Enable them for the application in the " <>
            "Discord developer portal. Continuing without them"
        )

        state = %{state | intents: intents}
        Process.sleep(state.backoff)
        reconnect(%{cancel_timers(state) | session_id: nil, seq: nil})

      _ ->
        fatal_disconnect(status, state)
    end
  end

  def handle_disconnect(%{reason: {:remote, code, _}} = status, state)
      when code in @fatal_close_codes do
    fatal_disconnect(status, state)
  end

  def handle_disconnect(%{reason: reason} = status, state) do
    # Count failures ourselves as well: a connection that is accepted and then
    # closed straight away resets WebSockex's own attempt counter.
    failures = max(state.failures + 1, Map.get(status, :attempt_number, 1))
    state = %{state | failures: failures} |> cancel_timers() |> maybe_drop_session(reason)
    wait = backoff(state.backoff, failures)

    Logger.warning("Discord gateway disconnected: #{inspect(reason)}. Reconnecting in #{wait}ms")
    Process.sleep(wait)

    reconnect(state)
  end

  defp fatal_disconnect(%{reason: {:remote, code, message}}, state) do
    Logger.error(
      "Discord gateway rejected the connection: #{code} #{inspect(message)}. " <>
        "Check the bot token and gateway settings. Retrying in #{state.fatal_backoff}ms"
    )

    Process.sleep(state.fatal_backoff)
    reconnect(%{cancel_timers(state) | session_id: nil, seq: nil})
  end

  # A session is resumed on the url Discord handed out with READY; a new
  # session always starts on the configured gateway url.
  defp reconnect(%{session_id: session_id, resume_url: resume_url} = state)
       when is_binary(session_id) and is_binary(resume_url) do
    {:reconnect, WebSockex.Conn.new(connect_url(resume_url)), state}
  end

  defp reconnect(state) do
    {:reconnect, WebSockex.Conn.new(connect_url(state.url)), %{state | resume_url: nil}}
  end

  defp connect_url(url) do
    "#{String.trim_trailing(url, "/")}/?v=#{@gateway_version}&encoding=etf"
  end

  ## Packets

  # 0 - Dispatch
  defp handle_packet(%{op: 0, t: type, d: data}, state) do
    state =
      case {type, data} do
        {:READY, %{session_id: session_id} = ready} ->
          Logger.info("Discord gateway ready")
          resume_url = Map.get(ready, :resume_gateway_url)
          %{state | session_id: session_id, resume_url: resume_url, failures: 0}

        {:RESUMED, _} ->
          Logger.info("Discord gateway resumed")
          %{state | failures: 0}

        _ ->
          state
      end

    GenServer.cast(state.consumer, {:discord_event, type, data, hd(@shard)})
    {:ok, state}
  end

  # 1 - Discord asks for a heartbeat right away
  defp handle_packet(%{op: 1}, state), do: {:reply, heartbeat(state), state}

  # 7 - Discord asks us to reconnect; a non-1000 close code keeps the session resumable
  defp handle_packet(%{op: 7}, state), do: {:close, {4000, "reconnect requested"}, state}

  # 9 - Invalid session; `d` says whether it can be resumed
  defp handle_packet(%{op: 9, d: true}, %{session_id: session_id} = state)
       when is_binary(session_id) do
    Logger.warning("Discord gateway session invalid, resuming")
    Process.send_after(self(), :resume, Enum.random(state.invalid_session_delay))
    {:ok, state}
  end

  defp handle_packet(%{op: 9}, state) do
    Logger.warning("Discord gateway session invalid, identifying again")
    Process.send_after(self(), :identify, Enum.random(state.invalid_session_delay))
    {:ok, %{state | session_id: nil, seq: nil}}
  end

  # 10 - Hello: start heartbeating, then identify or resume
  defp handle_packet(%{op: 10, d: %{heartbeat_interval: interval}}, state) do
    state = cancel_timers(state)
    # The first heartbeat is sent after a random part of the interval.
    timer = Process.send_after(self(), :heartbeat, :rand.uniform(interval))
    state = %{state | heartbeat_interval: interval, heartbeat_timer: timer, ack_pending: false}

    if state.session_id && state.seq do
      {:reply, resume(state), state}
    else
      {:reply, identify(state), state}
    end
  end

  # 11 - Heartbeat acknowledged
  defp handle_packet(%{op: 11}, state), do: {:ok, %{state | ack_pending: false}}

  defp handle_packet(packet, state) do
    Logger.debug("Discord gateway ignored packet: #{inspect(packet)}")
    {:ok, state}
  end

  defp track_sequence(state, %{s: seq}) when is_integer(seq), do: %{state | seq: seq}
  defp track_sequence(state, _packet), do: state

  ## Commands

  defp heartbeat(state), do: command(1, state.seq)

  defp identify(state) do
    {os_family, os_name} = :os.type()

    command(2, %{
      "token" => state.token,
      "intents" => intents_bitfield(state.intents),
      "properties" => %{
        "os" => "#{os_family} #{os_name}",
        "browser" => "NicelyBot",
        "device" => "NicelyBot"
      },
      "compress" => false,
      "large_threshold" => 250,
      "shard" => @shard,
      "presence" => %{"activities" => [], "status" => "online", "since" => nil, "afk" => false}
    })
  end

  defp resume(state) do
    command(6, %{"token" => state.token, "session_id" => state.session_id, "seq" => state.seq})
  end

  defp command(op, data), do: {:binary, :erlang.term_to_binary(%{"op" => op, "d" => data})}

  ## Helpers

  defp intents_bitfield(intents) do
    Enum.reduce(intents, 0, fn intent, acc ->
      Bitwise.bor(acc, Bitwise.bsl(1, Map.fetch!(@intent_bits, intent)))
    end)
  end

  defp cancel_timers(state) do
    for timer <- [state.heartbeat_timer, state.hello_timer], is_reference(timer) do
      Process.cancel_timer(timer)
    end

    %{state | heartbeat_timer: nil, hello_timer: nil}
  end

  defp maybe_drop_session(state, {:remote, code, _message})
       when code in @new_session_close_codes do
    %{state | session_id: nil, seq: nil}
  end

  defp maybe_drop_session(state, _reason), do: state

  defp backoff(base, failures) do
    min(base * Integer.pow(2, min(failures - 1, 10)), @max_backoff)
  end

  defp atomify(%{} = map) do
    Map.new(map, fn {key, value} -> {to_atom(key), atomify(value)} end)
  end

  defp atomify(list) when is_list(list), do: Enum.map(list, &atomify/1)
  defp atomify(other), do: other

  defp to_atom(key) when is_binary(key), do: String.to_atom(key)
  defp to_atom(key), do: key
end
