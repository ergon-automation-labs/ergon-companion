defmodule BotArmyCompanion.Doll00Mocker do
  @moduledoc """
  Autonomous trigger for mocking Doll00 via the Wife-Care mailbox.

  This worker periodically decides to send a "mocking" message to the lens.
  It delegates the actual content generation to the Wife-Care bot via the
  `wife_care.control_panel.mailbox.trigger` NATS subject.
  """

  use GenServer
  require Logger

  # Random range for the next trigger (1 to 4 hours)
  @min_interval_sec 1 * 60 * 60
  @max_interval_sec 4 * 60 * 60

  # Possible senders for mocking messages
  @senders ["Doll01", "Doll02", "Doll03", "Nyx", "Skippy", "BotArmy.Core"]

  def start_link(opts \\ %{}) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Logger.info("[Doll00Mocker] Starting autonomous mocking loop")
    schedule_next_trigger()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:trigger_mock, state) do
    Task.start(fn -> trigger_mocking_message() end)
    schedule_next_trigger()
    {:noreply, state}
  end

  defp schedule_next_trigger do
    interval = :rand.uniform(@max_interval_sec - @min_interval_sec) + @min_interval_sec
    Process.send_after(self(), :trigger_mock, interval * 1000)
    Logger.debug("[Doll00Mocker] Next mocking trigger scheduled in #{div(interval, 60)} minutes")
  end

  defp trigger_mocking_message do
    sender = Enum.random(@senders)

    payload = %{"sender" => sender}

    case BotArmyLibraryRuntime.NATS.Publisher.request(
           "wife_care.control_panel.mailbox.trigger",
           payload
         ) do
      {:ok, reply} ->
        Logger.info("[Doll00Mocker] Triggered mocking message from #{sender}: #{inspect(reply)}")

      {:error, reason} ->
        Logger.warning(
          "[Doll00Mocker] Failed to trigger mocking message from #{sender}: #{inspect(reason)}"
        )
    end
  end
end
