class AddSkipReasonAndRunningIndexToAgentRuns < ActiveRecord::Migration[8.0]
  def change
    add_column :agent_runs, :skip_reason, :string
    add_index :agent_runs,
              :target_week_key,
              unique: true,
              where: "status = 'running'",
              name: "index_agent_runs_unique_running_per_week"
  end
end
