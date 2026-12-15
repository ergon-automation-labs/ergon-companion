defmodule BotArmyCompanion.Handlers.ReflectionHandler do
  @moduledoc """
  Companion reflection handler - reflects on Abby's context and system state.

  Gathers system state, rotates through reflection angles (personal, bot army,
  outreach, life balance), and writes observations to PARA.
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.NATS.RemoteCluster
  alias BotArmyCompanion.JobStatus
  alias BotArmyCompanion.Private
  alias BotArmyCompanion.Wins
  alias BotArmyCompanion.ReflectionFormatter

  @doc "Trigger a reflection on the specified angle or a random one"
  def execute_reflection(angle \\ nil) do
    start_time = System.monotonic_time(:millisecond)

    case gather_system_state() do
      {:ok, state} ->
        # If angle not specified, use state's angle; otherwise use specified angle
        state_with_angle = if angle, do: %{state | angle: angle}, else: state

        case generate_reflection(state_with_angle) do
          {:ok, reflection} ->
            duration = System.monotonic_time(:millisecond) - start_time
            Logger.info("Companion reflection completed in #{duration}ms")

            # Persist to PARA
            write_to_para(reflection)

            {:ok, reflection}

          {:error, reason} ->
            Logger.error("Companion reflection generation failed: #{Private.describe(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Companion reflection state gathering failed: #{Private.describe(reason)}")
        {:error, reason}
    end
  end

  defp gather_system_state do
    # Gather comprehensive context for reflection: bot health, tasks, friction, calendar, inbox
    angle = get_reflection_angle()
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

    # Fetch context in parallel (non-blocking)
    bot_health = fetch_bot_health()
    active_tasks = fetch_active_tasks()
    friction_summary = fetch_friction_summary(7)
    calendar_events = fetch_calendar_events()
    inbox_status = fetch_inbox_status()
    daily_log = fetch_recent_daily_log()
    adventure_log = adventure_log()

    {:ok,
     %{
       angle: angle,
       timestamp: timestamp,
       bot_health: bot_health,
       active_tasks: active_tasks,
       friction_summary: friction_summary,
       calendar_events: calendar_events,
       inbox_status: inbox_status,
       daily_log: daily_log,
       adventure_log: adventure_log
     }}
  end

  defp fetch_bot_health do
    # Fetch bot health snapshot from bridge or registry
    case call_nats_subject("bot.army.registry.query", %{"service" => "all"}, 3_000) do
      {:ok, %{"data" => %{"bots" => bots}}} ->
        unhealthy =
          bots
          |> Enum.filter(fn bot -> bot["status"] != "healthy" end)
          |> Enum.map(fn bot -> "#{bot["name"]}: #{bot["status"]}" end)

        case unhealthy do
          [] -> "All bots healthy"
          issues -> "Issues: #{Enum.join(issues, "; ")}"
        end

      _ ->
        "Bot health: unavailable"
    end
  rescue
    _ -> "Bot health: error fetching"
  end

  defp fetch_active_tasks do
    # Fetch active GTD tasks to understand what you're working on
    case call_nats_subject("bridge.task.list", %{"status" => "active"}, 5_000) do
      {:ok, %{"data" => %{"tasks" => tasks}}} ->
        count = length(tasks)

        top_3 =
          tasks
          |> Enum.take(3)
          |> Enum.map(fn t -> "• #{t["title"]}" end)
          |> Enum.join("\n")

        "Active tasks: #{count}\nTop priorities:\n#{top_3}"

      _ ->
        "Active tasks: unavailable"
    end
  rescue
    _ -> "Active tasks: error fetching"
  end

  defp fetch_friction_summary(days) do
    # Fetch friction points from last N days to understand system pain
    case call_nats_subject("system.friction.summary", %{"days" => days}, 3_000) do
      {:ok, %{"data" => %{"summary" => summary}}} ->
        top_3 =
          summary
          |> Enum.take(3)
          |> Enum.map(fn f -> "• #{f["reason"]}: #{f["count"]}x" end)
          |> Enum.join("\n")

        "Top friction (#{days}d): #{Enum.sum(Map.values(summary))}\n#{top_3}"

      _ ->
        "Friction: unavailable"
    end
  rescue
    _ -> "Friction: error fetching"
  end

  defp fetch_calendar_events do
    # Fetch upcoming calendar events to understand what's coming
    case call_nats_subject("calendar.events.upcoming", %{"days" => 14}, 3_000) do
      {:ok, %{"data" => %{"events" => events}}} ->
        count = length(events)
        next_event = List.first(events)

        if next_event do
          "Calendar: #{count} events upcoming\nNext: #{next_event["title"]} (#{next_event["date"]})"
        else
          "Calendar: empty"
        end

      _ ->
        "Calendar: unavailable"
    end
  rescue
    _ -> "Calendar: error fetching"
  end

  defp fetch_inbox_status do
    # Fetch inbox to understand communication backlog
    case call_nats_subject("inbox.status", %{}, 3_000) do
      {:ok, %{"data" => %{"count" => count, "oldest_age_hours" => age}}} ->
        if count > 0 do
          "Inbox: #{count} waiting (oldest: #{age}h old)"
        else
          "Inbox: clear"
        end

      _ ->
        "Inbox: unavailable"
    end
  rescue
    _ -> "Inbox: error fetching"
  end

  defp fetch_recent_daily_log do
    # Fetch today's and yesterday's daily log entries to see what actually got done
    case call_nats_subject(
           "para.fs.read",
           %{"relative_path" => "projects/Bot Army/progress/DAILY_LOG.md"},
           3_000
         ) do
      {:ok, %{"data" => %{"content" => content}}} ->
        # Extract today's section (most recent entries)
        lines = String.split(content, "\n")

        today_entries =
          lines
          |> Enum.filter(fn line -> String.starts_with?(line, "- ") end)
          |> Enum.take(5)
          |> Enum.join("\n")

        if byte_size(today_entries) > 0 do
          "Recent progress:\n#{today_entries}"
        else
          "Daily log: no recent entries"
        end

      _ ->
        "Daily log: unavailable"
    end
  rescue
    _ -> "Daily log: unavailable"
  end

  # --- The party's adventures ---

  # Where the table lives: the same two questions the party phone asks, so the
  # reflection and the screen see one table and not two.
  @adventure_sessions_subject "rpg.session.list"
  @adventure_window_subject "rpg.session.gather_context"

  # Bounded so one long table cannot become the whole prompt: the newest turns,
  # each trimmed to a readable line.
  @adventure_turns 5
  @adventure_turn_chars 300

  @doc """
  What the companion knows about the table right now, read from the running window.

  Read from the same two subjects the party screen asks, rather than from the GTD
  tasks the party is made of, so a reflection on the party reflects the play and not
  the plan — and so its words are evidence instead of invention.

  Public on purpose. A log nobody can read back is a log nobody can trust, and the
  two nothings it can return — no window has been opened, the window could not be
  read — are different claims that only mean something if a caller can ask for
  either one on a live system.
  """
  def adventure_log, do: adventure_log(&read_sessions/0)

  @doc """
  The same read, with the session read injected.

  The window read still goes out over NATS — this seam exists so a test can pin which
  answer the formatter is handed, without a socket. That is not a hypothetical: the
  first version of this function unwrapped the read and passed the payload on, so
  every live call answered "unavailable" while every unit test passed, because the
  tests handed the formatter the shape the caller no longer produced.
  """
  def adventure_log(read_sessions) when is_function(read_sessions, 0) do
    adventure_log(read_sessions.(), &read_window/1)
  rescue
    _ -> "Adventures: unavailable"
  end

  defp read_sessions, do: call_nats_subject(@adventure_sessions_subject, %{}, 5_000)
  defp read_window(body), do: call_nats_subject(@adventure_window_subject, body, 5_000)

  @doc """
  The adventure log, built from the session list's raw answer and a reader for the
  window's raw answer.

  Public and pure so the honesty rules are pinned by tests instead of by hope. There
  are three different nothings here and they are not interchangeable: no window has
  been opened (a fact), a window that could not be read (a refusal), and a window with
  nothing written at the table (a fact — an empty table is not a missing one).
  """
  def adventure_log({:ok, %{"data" => %{"sessions" => sessions}}}, read_window)
      when is_list(sessions) do
    case adventure_window(sessions) do
      {:ok, session} ->
        session
        |> adventure_lines(read_window.(%{"session_id" => session["id"]}))
        |> Enum.join("\n")

      :none ->
        "Adventures: no window has been opened yet"
    end
  end

  def adventure_log(_list_reply, _read_window), do: "Adventures: unavailable"

  # The window to reflect on: the one that is open, or else the one most recently
  # touched. Both timestamps are ISO-8601, so the newest is the largest string.
  defp adventure_window(sessions) do
    case Enum.find(sessions, &(&1["status"] == "active")) do
      nil ->
        sessions
        |> Enum.filter(&is_binary(&1["id"]))
        |> Enum.sort_by(&(&1["updated_at"] || ""), :desc)
        |> List.first()
        |> case do
          nil -> :none
          session -> {:ok, session}
        end

      session ->
        {:ok, session}
    end
  end

  defp adventure_lines(session, window) do
    ["Adventures: #{adventure_head(session, window)}", party_line(window), turns_line(window)]
  end

  defp adventure_head(session, {:ok, %{"data" => data}}) when is_map(data) do
    "#{describe_scene(session)}, #{status_of(session)}, #{turn_phrase(data["scene_facts"])}"
  end

  defp adventure_head(session, _unreadable) do
    "#{describe_scene(session)}, #{status_of(session)} — the window could not be read, " <>
      "so its turns are unreported"
  end

  defp describe_scene(session) do
    case session["scene_description"] do
      scene when is_binary(scene) and scene != "" -> "\"#{scene}\""
      _unnamed -> "an unnamed scene"
    end
  end

  defp status_of(session), do: session["status"] || "status unreported"

  defp turn_phrase(facts) when is_list(facts), do: "#{length(facts)} turns at the table"

  defp turn_phrase(_unreported), do: "an unreported number of turns at the table"

  defp party_line({:ok, %{"data" => data}}) when is_map(data), do: party_line(data["party"])
  defp party_line({:ok, _other}), do: "The roster was not in the answer."

  defp party_line(%{"members" => members}) when is_list(members), do: members_line(members)
  defp party_line(%{"members" => _unreported}), do: "The roster could not be read."

  defp party_line(party) when is_map(party) and map_size(party) == 0,
    do: "She walks with no one yet."

  defp party_line(nil), do: "The roster could not be read."
  defp party_line(_unreadable), do: "The roster could not be read."

  defp members_line([]), do: "She walks with no one yet."

  defp members_line(members) do
    case members |> Enum.map(&member_name/1) |> Enum.reject(&is_nil/1) do
      [] -> "She walks with #{length(members)} companions the roster does not name."
      names -> "She walks with #{Enum.join(names, ", ")}."
    end
  end

  defp member_name(%{"name" => name}) when is_binary(name) and name != "", do: name
  defp member_name(_unnamed), do: nil

  defp turns_line({:ok, %{"data" => %{"scene_facts" => facts}}}) when is_list(facts),
    do: turns_line(facts)

  defp turns_line({:ok, %{"data" => data}}) when is_map(data),
    do: "The table's turns were not in the answer."

  defp turns_line([]), do: "Nothing has been written at the table yet."

  defp turns_line(facts) when is_list(facts) do
    case facts
         |> Enum.take(@adventure_turns)
         |> Enum.map(&trim_turn/1)
         |> Enum.reject(&(&1 == "")) do
      [] -> "Nothing has been written at the table yet."
      turns -> "Recently at the table:\n#{Enum.map_join(turns, "\n", &"• #{&1}")}"
    end
  end

  defp turns_line(_unreadable), do: "The table's turns could not be read."

  defp trim_turn(turn) when is_binary(turn), do: String.slice(turn, 0, @adventure_turn_chars)
  defp trim_turn(_not_text), do: ""

  defp get_reflection_angle do
    # Fetch a random active thought from the database.
    # Fallback to angle 0 (guaranteed to exist from seed) if database query fails.
    case BotArmyCompanion.Thoughts.get_random_active_thought() do
      {:ok, thought} -> thought.angle
      :error -> 0
    end
  end

  # Deterministic, non-LLM check: flags hardcoded date mentions (e.g. "Aug
  # 6-Sep 11") in active reflection thoughts so a stale reference doesn't sit
  # unnoticed once the event it describes has passed. Best-effort — never
  # blocks or fails the reflection cycle itself.
  defp audit_stale_dates do
    content = format_date_audit(BotArmyCompanion.Thoughts.audit_dates())

    payload = %{
      "schema_version" => "1.0",
      "relative_path" => "areas/companion/observations/stale-dates.md",
      "content" => content,
      "mode" => "write"
    }

    case call_nats_subject("para.fs.write", payload, 5_000) do
      {:ok, _} ->
        :ok

      error ->
        Logger.warning(
          "audit_stale_dates: para.fs.write failed (non-fatal): #{Private.describe(error)}"
        )
    end
  rescue
    e -> Logger.warning("audit_stale_dates: failed (non-fatal): #{Private.describe(e)}")
  end

  defp format_date_audit([]) do
    """
    ## Date audit — #{DateTime.utc_now() |> DateTime.to_iso8601()}

    No hardcoded dates found in active reflection thoughts.
    """
  end

  defp format_date_audit(flagged) do
    lines =
      Enum.map(flagged, fn %{angle: angle, dates: dates} ->
        "- angle #{angle}: #{Enum.join(dates, ", ")}"
      end)

    """
    ## Date audit — #{DateTime.utc_now() |> DateTime.to_iso8601()}

    Hardcoded dates found in active reflection thought seeds — verify still current
    (bot_army_companion/lib/bot_army_companion/thoughts.ex, seed_default_thoughts/0):

    #{Enum.join(lines, "\n")}
    """
  end

  defp generate_reflection(%{angle: angle} = state) do
    Logger.debug("generate_reflection: Starting for angle #{angle}")

    case get_reflection_query(angle) do
      {:ok, query} ->
        Logger.debug("generate_reflection: Got query for angle #{angle}")
        generate_reflection_with_query(state, query, angle)

      :error ->
        Logger.error("generate_reflection: No reflection query found for angle #{angle}")
        {:error, "No reflection query found for angle #{angle}"}
    end
  end

  defp generate_reflection_with_query(state, query, angle) do
    # Fetch prior reflection history
    history_res = BotArmyCompanion.ReflectionHistory.summarize_prior_reflections(angle, 5)
    # Fetch recent wins
    wins_res = Wins.fetch_recent_wins()

    history =
      case history_res do
        {:ok, h} -> h
        _ -> %{count: 0, context: ""}
      end

    wins =
      case wins_res do
        wins when is_list(wins) -> wins
        _ -> []
      end

    # Pass system state for rich context
    system_state = Map.drop(state, [:angle, :timestamp])
    enhanced_query = enhance_query_with_context(query, history, wins, system_state)

    Logger.debug(
      "generate_reflection: Enhanced query with #{history.count} prior reflections, #{length(wins)} wins, and system context"
    )

    generate_reflection_from_query(state, enhanced_query)
  end

  defp generate_reflection_from_query(state, query) do
    case request_bridge_chat(query) do
      {:ok, response} ->
        Logger.debug("generate_reflection: Got bridge.chat response")

        # The bridge returns a canned response (not an error) when its LLM service
        # is unavailable — catch it here so we never persist "I'm not available
        # right now" as a reflection (happened 2026-09-02 15:56).
        if llm_unavailable_response?(response) do
          Logger.warning(
            "generate_reflection: bridge returned LLM-unavailable canned response — skipping reflection"
          )

          {:error, "LLM service unavailable"}
        else
          {:ok, Map.put(state, :reflection, response)}
        end

      error ->
        Logger.error("generate_reflection: bridge.chat failed: #{inspect(error)}")
        error
    end
  end

  defp enhance_query_with_context(query, history, wins, system_state \\ %{}) do
    context_parts = []

    # Add system state context
    context_parts =
      if system_state[:bot_health] do
        ["System State:\n#{system_state[:bot_health]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:active_tasks] do
        ["#{system_state[:active_tasks]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:friction_summary] do
        ["#{system_state[:friction_summary]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:calendar_events] do
        ["#{system_state[:calendar_events]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:inbox_status] do
        ["#{system_state[:inbox_status]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:daily_log] do
        ["#{system_state[:daily_log]}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if system_state[:adventure_log] do
        ["#{system_state[:adventure_log]}" | context_parts]
      else
        context_parts
      end

    # Add prior reflections and wins (existing context)
    context_parts =
      if history.count > 0 and byte_size(history.context) > 0 do
        ["Prior reflection patterns: #{history.context}" | context_parts]
      else
        context_parts
      end

    context_parts =
      if length(wins) > 0 do
        wins_text = Enum.map_join(wins, "\n", fn win -> "• #{win}" end)
        ["Recent wins this week: #{wins_text}" | context_parts]
      else
        context_parts
      end

    if Enum.empty?(context_parts) do
      query
    else
      """
      #{query}

      Current situation:
      #{Enum.join(context_parts, "\n\n")}
      """
    end
  end

  defp get_reflection_query(angle) do
    case BotArmyCompanion.Thoughts.get_thought_by_angle(angle) do
      %{query: query} -> {:ok, query}
      nil -> :error
    end
  end

  # Matches the canned response ClaudeBridge.ChatResponder emits when its LLM
  # service is unavailable (chat_responder.ex) — see generate_reflection_from_query.
  defp llm_unavailable_response?(text) when is_binary(text) do
    String.contains?(text, "I'm not available right now")
  end

  defp llm_unavailable_response?(_), do: false

  defp request_bridge_chat(query) do
    Logger.debug("request_bridge_chat: starting (#{Private.describe(query)})")

    payload = %{
      "query" => query,
      "context_id" => "companion-heartbeat-#{System.os_time(:second)}"
    }

    Logger.debug("request_bridge_chat: payload (#{Private.describe(payload)})")

    case call_nats_subject("bridge.chat", payload, 35_000) do
      {:ok, response} ->
        Logger.debug("request_bridge_chat: got a response (#{Private.describe(response)})")

        # Handle both sync (direct response) and async (job_id) responses
        case response do
          %{"data" => %{"response" => text}} ->
            # Synchronous response (legacy)
            Logger.debug(
              "request_bridge_chat: Extracted text response (#{String.length(text)} chars)"
            )

            {:ok, text}

          %{"job_id" => job_id, "status" => "accepted"} ->
            # Asynchronous response - poll for results
            Logger.debug("request_bridge_chat: Got async job_id=#{job_id}, polling for results")
            poll_job_result(job_id)

          _ ->
            Logger.error("bridge.chat unexpected response shape: #{Private.describe(response)}")

            {:error, "Invalid response format from bridge.chat"}
        end

      error ->
        Logger.error("bridge.chat call_nats_subject error: #{inspect(error)}")
        error
    end
  end

  # How long the companion waits for the bridge to finish a reflection.
  #
  # It waits LONGER than the bridge waits for the model (15 min) on purpose: the
  # bridge is the one bot that can tell us an llm job timed out, and a caller that
  # hangs up first can only replace that verdict with a vaguer one of its own. On
  # 2026-10-01 a 60 s budget here ended reflections whose answers were minutes away.
  @job_wait_budget_ms 1_080_000
  @job_status_timeout_ms 5_000
  @job_poll_quick_ms 1_000
  @job_poll_slow_ms 5_000
  @job_poll_quick_window_ms 30_000

  @doc """
  The companion's wait budget, in milliseconds.

  Public because it is a promise about another bot: the bridge gives up on an llm
  job after 15 minutes, so this figure has to stay above that. A caller that hangs
  up first can only replace the bridge's own verdict ("the llm job timed out") with
  a vaguer one of its own, which is what the old 60 s budget did here.
  """
  @spec job_wait_budget_ms() :: pos_integer()
  def job_wait_budget_ms, do: @job_wait_budget_ms

  defp poll_job_result(job_id), do: poll_job_result(job_id, 0, @job_wait_budget_ms)

  defp poll_job_result(job_id, waited_ms, budget_ms) do
    case call_nats_subject("bridge.job.status", %{"job_id" => job_id}, @job_status_timeout_ms) do
      {:ok, reply} -> job_status_step(reply, job_id, waited_ms, budget_ms)
      error -> retry_job_status(error, job_id, waited_ms, budget_ms)
    end
  end

  @doc """
  How long to wait before asking again, given how long we have already waited.

  A second while the answer is likely to be quick, five once it is clearly long:
  polling a slow model every second is 900 questions for one answer. Public and
  pure so the rule can be asserted without a broker.
  """
  @spec poll_delay(non_neg_integer()) :: pos_integer()
  def poll_delay(waited_ms) when waited_ms < @job_poll_quick_window_ms, do: @job_poll_quick_ms
  def poll_delay(_waited_ms), do: @job_poll_slow_ms

  defp keep_waiting(job_id, waited_ms, budget_ms) do
    delay = poll_delay(waited_ms)

    if waited_ms + delay >= budget_ms do
      Logger.error("poll_job_result: gave up after #{div(waited_ms, 1000)}s of waiting")
      {:error, "Job timeout: the answer did not arrive in time"}
    else
      Process.sleep(delay)
      poll_job_result(job_id, waited_ms + delay, budget_ms)
    end
  end

  # What a status reply *means* is not decided here: `JobStatus` owns the words,
  # because the bridge says `processing` where the llm bot says `pending`, and
  # reading one bot's vocabulary against the other bot's replies is what failed
  # this lane (2026-10-01 06:02) — a running job logged as an error, once a
  # second, until the reflection gave up on work that was being done.
  defp job_status_step(reply, job_id, waited_ms, budget_ms) do
    case JobStatus.step(reply) do
      {:done, result} ->
        Logger.debug("poll_job_result: Job completed after #{div(waited_ms, 1000)}s")
        extract_result_text(result)

      {:failed, error} ->
        Logger.error("poll_job_result: Job error: #{Private.describe(error)}")
        {:error, "Job failed: #{Private.describe(error)}"}

      :wait ->
        Logger.debug("poll_job_result: Job still running (#{div(waited_ms, 1000)}s waited)")
        keep_waiting(job_id, waited_ms, budget_ms)

      :missing ->
        Logger.error("poll_job_result: the bridge does not know job #{job_id}")
        {:error, "Job failed: the bridge does not know that job"}

      :unreadable ->
        retry_job_status(reply, job_id, waited_ms, budget_ms)
    end
  end

  defp retry_job_status(reason, job_id, waited_ms, budget_ms) do
    Logger.error("poll_job_result: Status check error: #{Private.describe(reason)}")
    keep_waiting(job_id, waited_ms, budget_ms)
  end

  # Extract text from various result formats
  defp extract_result_text(%{"response" => text}) when is_binary(text), do: {:ok, text}

  defp extract_result_text(%{"data" => %{"response" => text}}) when is_binary(text),
    do: {:ok, text}

  defp extract_result_text(text) when is_binary(text), do: {:ok, text}

  defp extract_result_text(result) do
    Logger.error("extract_result_text: Unexpected result format: #{Private.describe(result)}")
    {:error, "Invalid result format from job"}
  end

  defp call_nats_subject(subject, payload, timeout_ms) do
    with {:ok, conn} <- get_nats_connection() do
      handle_nats_response(
        Gnat.request(conn, subject, Jason.encode!(payload), receive_timeout: timeout_ms),
        subject
      )
    end
  end

  defp handle_nats_response({:ok, msg}, subject) do
    case Jason.decode(msg.body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:ok, msg.body}
    end
  end

  defp handle_nats_response({:error, :timeout}, _subject) do
    {:error, "NATS request timeout"}
  end

  defp handle_nats_response({:error, :no_responders}, subject) do
    {:error, "No responders available for #{subject}"}
  end

  defp get_nats_connection do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_to_para(reflection) do
    Logger.debug("write_to_para: formatting a reflection (#{Private.describe(reflection)})")

    angle = Map.get(reflection, :angle, "unknown")
    timestamp = Map.get(reflection, :timestamp, DateTime.utc_now() |> DateTime.to_iso8601())

    # Use new formatter with tags and wikilinks, fallback if it fails
    formatted_content =
      case ReflectionFormatter.format_reflection(reflection) do
        {:ok, content} ->
          content

        {:error, reason} ->
          Logger.warning("Formatter failed: #{reason}, using plain format")
          "## #{timestamp}\n\n#{Map.get(reflection, :reflection, "")}\n"
      end

    # Updated path: areas/Companion/reflections/YYYY-MM-DD_angle_title.md
    relative_path = "areas/Companion/reflections/#{Date.utc_today()}_#{angle}_reflection.md"
    content = formatted_content

    Logger.debug(
      "write_to_para: Path=#{relative_path}, content_size=#{String.length(content)} bytes"
    )

    payload = %{
      "schema_version" => "1.0",
      "relative_path" => relative_path,
      "content" => content,
      "mode" => "append"
    }

    Logger.debug("write_to_para: Sending payload to para.fs.write")

    # First try the local NATS connection (works if on air or if leafnode routes properly)
    case call_nats_subject("para.fs.write", payload, 5_000) do
      {:ok, %{"ok" => false} = response} ->
        reason = Map.get(response, "error", "unknown error")
        Logger.error("para.fs.write rejected #{relative_path}: #{reason}")
        {:error, "para.fs.write rejected: #{reason}"}

      {:ok, response} ->
        Logger.info(
          "para.fs.write succeeded for #{relative_path} (#{Private.describe(response)})"
        )

        {:ok, "written"}

      {:error, "No responders available for para.fs.write"} ->
        Logger.info("para.fs.write: No responders on this node's broker")
        call_para_on_air(payload, relative_path)

      error ->
        Logger.error("para.fs.write failed for #{relative_path}: #{inspect(error)}")
        error
    end
  end

  # PARA's responder may live on the other node's broker: air and mini run separate
  # NATS clusters. That makes this a cross-cluster request, and it goes through
  # RemoteCluster rather than a hand-rolled Gnat link, because that module is where a
  # literal port cannot be, the link is closed on every path, and a test run is
  # refused the fleet's broker. (This call site used to do all three by hand, and got
  # each of them wrong: `port: 4222` hardcoded, `Gnat.close/1` — a function that does
  # not exist — and no test-run guard at all.)
  defp call_para_on_air(payload, relative_path) do
    air_host = BotArmyLibraryRuntime.ConfigLoader.get("AIR_TAILSCALE_IP", "100.90.128.89")
    air_port = air_port()
    subject = "para.fs.write"

    Logger.info("para.fs.write: asking air's broker at #{air_host}:#{air_port}")

    case RemoteCluster.request(air_host, air_port, subject, Jason.encode!(payload),
           receive_timeout: 5_000
         ) do
      {:ok, body} ->
        interpret_para_reply(body, relative_path, "air")

      {:error, :fleet_broker_in_test} ->
        Logger.warning(
          "para.fs.write: refusing air's broker from a test run (the request was not sent)"
        )

        {:error, "para.fs.write refused the fleet broker in a test run"}

      {:error, :timeout} ->
        {:error, "para.fs.write timeout via air's broker"}

      {:error, reason} ->
        Logger.error("para.fs.write: air's broker did not answer: #{inspect(reason)}")
        {:error, "Could not reach PARA on air"}
    end
  end

  # The port belongs to the deployment, not to this module. Salt writes AIR_NATS_PORT
  # into the bot's config file from the pillar; 4222 is only this expression's default
  # because that is the fleet's broker port on both nodes.
  defp air_port do
    case BotArmyLibraryRuntime.ConfigLoader.get("AIR_NATS_PORT", "4222") do
      port when is_integer(port) ->
        port

      port ->
        case Integer.parse(to_string(port)) do
          {value, _rest} ->
            value

          :error ->
            Logger.warning("para.fs.write: AIR_NATS_PORT=#{inspect(port)} is not a port; using 4222")
            4222
        end
    end
  end

  defp interpret_para_reply(body, relative_path, via) do
    case Jason.decode(body) do
      {:ok, %{"ok" => true}} ->
        Logger.info("para.fs.write succeeded via #{via} for #{relative_path}")
        {:ok, "written"}

      {:ok, %{"ok" => false} = response} ->
        reason = Map.get(response, "error", "unknown error")
        Logger.error("para.fs.write rejected via #{via}: #{reason}")
        {:error, "para.fs.write rejected: #{reason}"}

      {:ok, _unexpected} ->
        # A responder that answers 200-shaped but not ok:true is still a write we
        # cannot confirm; say so instead of claiming success.
        Logger.error("para.fs.write: #{via} answered without an ok field")
        {:error, "para.fs.write: unrecognised reply from #{via}"}

      {:error, _} ->
        Logger.error("para.fs.write: #{via} answered with a non-JSON body")
        {:error, "para.fs.write: non-JSON reply from #{via}"}
    end
  end

  defp format_para_content(reflection) do
    timestamp = Map.get(reflection, :timestamp, DateTime.utc_now() |> DateTime.to_iso8601())
    text = Map.get(reflection, :reflection, "")

    """
    ## #{timestamp}

    #{text}

    """
  end

  defp publish_event(result) do
    envelope = %{
      "event" => "companion.heartbeat.complete",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "payload" => result
    }

    Publisher.publish("companion.events", envelope)
  end
end
