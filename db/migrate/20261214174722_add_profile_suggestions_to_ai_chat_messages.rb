class AddProfileSuggestionsToAiChatMessages < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_messages, :profile_suggestions, :jsonb, default: [], null: false
  end
end
