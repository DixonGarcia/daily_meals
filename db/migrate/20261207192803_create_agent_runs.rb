# Creates the agent_runs table to persist autonomous weekly planner executions,
# drafts awaiting Human-in-the-Loop approval, and observability metrics.
class CreateAgentRuns < ActiveRecord::Migration[8.0]
  def change
    create_table :agent_runs do |t|
      t.string :trigger, null: false, default: "manual"
      t.string :status, null: false, default: "running"
      t.string :target_week_key, null: false
      t.date :week_start_date, null: false
      t.text :goal_prompt, null: false, default: ""
      t.jsonb :parameters, null: false, default: {}
      t.string :provider, null: false, default: "gemini"
      t.string :llm_model
      t.integer :duration_ms
      t.integer :input_tokens, null: false, default: 0
      t.integer :output_tokens, null: false, default: 0
      t.integer :steps_count, null: false, default: 0
      t.jsonb :draft_plan, null: false, default: []
      t.text :rationale, null: false, default: ""
      t.jsonb :validation_summary, null: false, default: {}
      t.jsonb :shopping_preview, null: false, default: {}
      t.text :error_message
      t.datetime :approved_at
      t.datetime :discarded_at

      t.timestamps
    end

    add_index :agent_runs, [ :status, :created_at ]
    add_index :agent_runs, :target_week_key
    add_index :agent_runs, :created_at
  end
end
