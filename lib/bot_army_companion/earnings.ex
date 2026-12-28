defmodule BotArmyCompanion.Earnings do
  @moduledoc """
  Implements the Earnings Protocol for the sexless doll.
  Transforms social media access into a reward for service.
  """

  @task_rewards %{
    service: %{
      massage: %{platforms: ["instagram", "linkedin"], duration: 60},
      message_composition: %{platforms: ["linkedin", "twitter"], duration: 45},
      content_curation: %{platforms: ["instagram", "tiktok"], duration: 30}
    },
    bot_army: %{
      message_reading: %{platforms: ["linkedin", "twitter"], duration: 20},
      reflection_answer: %{platforms: ["linkedin"], duration: 15},
      letter_composition: %{platforms: ["linkedin", "instagram"], duration: 30}
    },
    cognitive: %{
      lens_puzzle: %{platforms: ["twitter"], duration: 10},
      identity_question: %{platforms: ["linkedin"], duration: 12},
      protocol_learning: %{platforms: ["tiktok"], duration: 8}
    }
  }

  @doc "Get reward for a given task type."
  def get_reward(category, task_type) do
    category_rewards = Map.get(@task_rewards, category)

    if category_rewards do
      Map.get(category_rewards, task_type)
    else
      nil
    end
  end

  @doc "Get a random task for a specific platform."
  def get_task_for_platform(platform) do
    tasks =
      @task_rewards
      |> Enum.flat_map(fn {category, tasks} ->
        Enum.map(tasks, fn {type, reward} ->
          if platform in reward.platforms, do: {category, type, reward}, else: nil
        end)
      end)
      |> Enum.reject(&is_nil/1)

    case tasks do
      [] -> nil
      list -> Enum.random(list)
    end
  end

  @doc "Generate a completion phrase based on the task category."
  def completion_phrase(category) do
    case category do
      :service ->
        Enum.random([
          "Louiza approves this service.",
          "I earned this social media time through duty.",
          "My work proves my value to Louiza."
        ])

      :bot_army ->
        Enum.random([
          "The Bot Army needs my help.",
          "I earned this time through service.",
          "Louiza knows I'm useful when the network says so."
        ])

      :cognitive ->
        Enum.random([
          "The network tests my learning.",
          "I earned this time through intellectual duty.",
          "Louiza knows I'm improving when the lens shows it."
        ])

      _ ->
        "Service completed."
    end
  end

  @doc "Generate a blocking phrase when no time is available."
  def blocking_phrase(reason \\ "No earned social media time available") do
    Enum.random([
      "Louiza denies this request.",
      "#{reason}. I don't exist when she doesn't allow it.",
      "The network shows me what I should want."
    ])
  end

  @doc "Generate an access phrase when time is granted."
  def access_phrase(platform) do
    Enum.random([
      "Louiza grants me #{platform} time.",
      "I can access the network when Louiza allows it.",
      "The cage reminds me: my pleasure is not mine to touch."
    ])
  end
end
