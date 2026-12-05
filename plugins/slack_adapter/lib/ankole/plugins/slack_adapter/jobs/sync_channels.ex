defmodule Ankole.Plugins.SlackAdapter.Jobs.SyncChannels do
  @moduledoc false

  alias Ankole.Plugins.SlackAdapter.Channels

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [fields: [:worker, :args], keys: [:agent_uid, :binding_name], period: 300]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"agent_uid" => agent_uid, "binding_name" => binding_name}} = job) do
    case Channels.sync_binding(agent_uid, binding_name) do
      {:error, %SlackOpenAPI.Error{reason: :rate_limited} = error} ->
        Channels.rate_limit_job_result(error, job)

      result ->
        result
    end
  end

  def perform(%Oban.Job{}), do: {:error, :missing_slack_channel_sync_binding}
end
