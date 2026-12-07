# Creates the agent_steps table to persist each tool call executed during an AgentRun,
# including arguments, summarized results, latency, and self-correction markers.
class CreateAgentSteps < ActiveRecord::Migration[8.0]
  def change
    create_table :agent_steps do |t|
      t.references :agent_run, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.integer :step_number, null: false
      t.string :tool_name, null: false
      t.jsonb :arguments_json, null: false, default: {}
      t.text :result_summary, null: false, default: ""
      t.jsonb :result_payload, null: false, default: {}
      t.integer :duration_ms, null: false, default: 0
      t.boolean :self_correction, null: false, default: false
      t.string :status, null: false, default: "ok"

      t.timestamps
    end

    add_index :agent_steps, [ :agent_run_id, :step_number ], unique: true
  end
end
