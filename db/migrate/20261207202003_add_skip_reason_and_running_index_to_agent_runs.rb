class AddSkipReasonAndRunningIndexToAgentRuns < ActiveRecord::Migration[8.0]
  def change
    add_column :agent_runs, :skip_reason, :string

    reversible do |dir|
      dir.up do
        dedup_sql = ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            UPDATE agent_runs
            SET status = ?, error_message = COALESCE(error_message, ?), updated_at = NOW()
            WHERE status = ?
              AND id NOT IN (
                SELECT MAX(id)
                FROM agent_runs
                WHERE status = ?
                GROUP BY target_week_key
              )
          SQL
          "failed",
          "Duplicate running execution recovered before adding unique running index.",
          "running",
          "running"
        ])
        execute(dedup_sql)
      end
    end

    add_index :agent_runs,
              :target_week_key,
              unique: true,
              where: "status = 'running'",
              name: "index_agent_runs_unique_running_per_week"
  end
end
