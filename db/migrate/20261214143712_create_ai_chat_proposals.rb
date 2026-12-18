class CreateAiChatProposals < ActiveRecord::Migration[8.0]
  def change
    create_table :ai_chat_proposals do |t|
      t.references :ai_chat_session, null: false, foreign_key: { on_delete: :cascade }
      t.references :ai_chat_message, null: true, foreign_key: { on_delete: :nullify }
      t.string :status, null: false, default: "active"
      t.jsonb :proposed_changes, null: false, default: []
      t.jsonb :proposed_dishes, null: false, default: []
      t.text :applied_summary
      t.datetime :applied_at
      t.datetime :superseded_at
      t.datetime :discarded_at

      t.timestamps
    end

    add_index :ai_chat_proposals, [ :ai_chat_session_id, :created_at ],
              name: "index_ai_chat_proposals_on_session_and_created_at"
    add_index :ai_chat_proposals, :ai_chat_session_id,
              unique: true,
              where: "status = 'active'",
              name: "index_ai_chat_proposals_unique_active_per_session"
  end
end
