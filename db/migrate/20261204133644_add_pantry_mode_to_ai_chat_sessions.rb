class AddPantryModeToAiChatSessions < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_sessions, :mode, :string, default: "menu", null: false
    add_column :ai_chat_sessions, :pending_pantry_changes, :jsonb, default: [], null: false
    add_index :ai_chat_sessions, :mode
  end
end
