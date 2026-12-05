defmodule Ankole.Plugins.SlackAdapter.Jobs.RefreshChannel do
  @moduledoc false

  alias Ankole.Plugins.SlackAdapter.Channels

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      fields: [:worker, :args],
      keys: [:agent_uid, :binding_name, :channel_id],
      period: 300
    ]

  @impl Oban.Worker
  def perform(
        %Oban.Job{
          args: %{
            "agent_uid" => agent_uid,
            "binding_name" => binding_name,
            "channel_id" => channel_id
          }
        } = job
      ) do
    case Channels.refresh_channel(agent_uid, binding_name, channel_id) do
      {:error, %SlackOpenAPI.Error{reason: :rate_limited} = error} ->
        Channels.rate_limit_job_result(error, job)

      result ->
        result
    end
  end

  def perform(%Oban.Job{}), do: {:error, :missing_slack_channel_refresh_binding}
end
