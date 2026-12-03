class AddConversationalPhaseToAiChatSessions < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_sessions, :phase, :string, default: "discussing", null: false
    add_column :ai_chat_sessions, :shortlist, :jsonb, default: [], null: false
    add_column :ai_chat_sessions, :ready_to_generate, :boolean, default: false, null: false
  end
end
