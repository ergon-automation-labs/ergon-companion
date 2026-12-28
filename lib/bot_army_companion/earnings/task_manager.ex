defmodule BotArmyCompanion.Earnings.TaskManager do
  @moduledoc """
  Manages the lifecycle of earnings tasks for the sexless doll.
  """
  use GenServer
  require Logger

  defstruct [
    # taskId -> %{type: cat, task: type, progress: 0, started_at: time}
    tasks: %{},
    # platform -> available_duration
    tokens: %{}
  ]

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def start_task(category, task_type) do
    GenServer.call(__MODULE__, {:start_task, category, task_type})
  end

  def update_progress(task_id, progress) do
    GenServer.cast(__MODULE__, {:update_progress, task_id, progress})
  end

  def complete_task(task_id) do
    GenServer.call(__MODULE__, {:complete_task, task_id})
  end

  def check_earnings(platform) do
    GenServer.call(__MODULE__, {:check_earnings, platform})
  end

  def deduct_earnings(platform, duration) do
    GenServer.call(__MODULE__, {:deduct_earnings, platform, duration})
  end

  # Server Callbacks

  @impl true
  def init(_) do
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:start_task, category, task_type}, _from, state) do
    task_id = :crypto.strong_rand_bytes(8) |> Base.encode16()

    new_task = %{
      category: category,
      task_type: task_type,
      progress: 0,
      started_at: System.system_time(:second)
    }

    new_state = %{state | tasks: Map.put(state.tasks, task_id, new_task)}

    Logger.info("[Earnings] Task started: #{task_type} (#{category}) - ID: #{task_id}")
    {:reply, task_id, new_state}
  end

  @impl true
  def handle_call({:complete_task, task_id}, _from, state) do
    case Map.get(state.tasks, task_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      task ->
        reward = BotArmyCompanion.Earnings.get_reward(task.category, task.task_type)

        if reward do
          # Award tokens for each platform in reward
          new_tokens =
            Enum.reduce(reward.platforms, state.tokens, fn platform, acc ->
              current = Map.get(acc, platform, 0)
              Map.put(acc, platform, current + reward.duration)
            end)

          new_state = %{state | tasks: Map.delete(state.tasks, task_id), tokens: new_tokens}

          Logger.info(
            "[Earnings] Task completed: #{task_id}. Awarded #{reward.duration} mins to #{Enum.join(reward.platforms, ", ")}"
          )

          {:reply, {:ok, reward}, new_state}
        else
          {:reply, {:error, :no_reward}, state}
        end
    end
  end

  @impl true
  def handle_call({:check_earnings, platform}, _from, state) do
    duration = Map.get(state.tokens, platform, 0)
    {:reply, duration, state}
  end

  @impl true
  def handle_call({:deduct_earnings, platform, duration}, _from, state) do
    current = Map.get(state.tokens, platform, 0)

    if current >= duration do
      remaining = current - duration
      new_state = %{state | tokens: Map.put(state.tokens, platform, remaining)}
      {:reply, {:ok, remaining}, new_state}
    else
      {:reply, {:error, :insufficient_tokens}, state}
    end
  end

  @impl true
  def handle_cast({:update_progress, task_id, progress}, state) do
    case Map.get(state.tasks, task_id) do
      nil ->
        :ok

      task ->
        new_task = %{task | progress: progress}
        # If 100%, we can auto-complete or wait for explicit signal
        if progress >= 100 do
          # Auto-complete
          # This is a cast, so we can't return a value, but we can trigger the call
          # In a real system, we'd probably send a message to ourselves
          send(self(), {:complete_task_auto, task_id})
        end

        new_state = %{state | tasks: Map.put(state.tasks, task_id, new_task)}
        # Logic to push progress to HUD would go here
        :ok
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:complete_task_auto, task_id}, state) do
    # We can't use handle_call here, so we implement the logic inline
    case Map.get(state.tasks, task_id) do
      nil ->
        {:noreply, state}

      task ->
        reward = BotArmyCompanion.Earnings.get_reward(task.category, task.task_type)

        if reward do
          new_tokens =
            Enum.reduce(reward.platforms, state.tokens, fn platform, acc ->
              current = Map.get(acc, platform, 0)
              Map.put(acc, platform, current + reward.duration)
            end)

          {:noreply, %{state | tasks: Map.delete(state.tasks, task_id), tokens: new_tokens}}
        else
          {:noreply, state}
        end
    end
  end
end
