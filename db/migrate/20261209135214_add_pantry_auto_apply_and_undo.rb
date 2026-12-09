class AddPantryAutoApplyAndUndo < ActiveRecord::Migration[8.0]
  def change
    add_column :household_settings, :pantry_auto_apply_enabled, :boolean, default: true, null: false
    add_column :ai_chat_messages, :pantry_applied_batch, :jsonb, default: {}, null: false
  end
end
