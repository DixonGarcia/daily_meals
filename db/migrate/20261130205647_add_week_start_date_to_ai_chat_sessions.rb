class AddWeekStartDateToAiChatSessions < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_sessions, :week_start_date, :date
  end
end
