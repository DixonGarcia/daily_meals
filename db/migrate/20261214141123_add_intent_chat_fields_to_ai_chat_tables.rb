# Adds intent-driven conversational chat metadata (intent, clarification flag,
# quick-reply chips, date-anchored proposed changes, and extracted rules) to
# ai_chat_messages and active date-anchored proposed_changes to ai_chat_sessions.
class AddIntentChatFieldsToAiChatTables < ActiveRecord::Migration[8.0]
  def change
    change_table :ai_chat_messages, bulk: true do |t|
      t.string :intent
      t.boolean :needs_clarification, default: false, null: false
      t.jsonb :quick_replies, default: [], null: false
      t.jsonb :proposed_changes, default: [], null: false
      t.jsonb :rules, default: [], null: false
    end

    add_column :ai_chat_sessions, :proposed_changes, :jsonb, default: [], null: false
  end
end
