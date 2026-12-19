class RemoveLegacyPlannerColumnsFromAiChatSessions < ActiveRecord::Migration[8.0]
  def change
    remove_column :ai_chat_sessions, :parameters, :jsonb, default: {}, null: false
    remove_column :ai_chat_sessions, :phase, :string, default: "discussing", null: false
    remove_column :ai_chat_sessions, :shortlist, :jsonb, default: [], null: false
    remove_column :ai_chat_sessions, :ready_to_generate, :boolean, default: false, null: false
  end
end
