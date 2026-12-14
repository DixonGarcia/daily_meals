class AddConversationRulesAndMealPlanExceptions < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_sessions, :conversation_rules, :jsonb, default: [], null: false

    change_table :meal_plans, bulk: true do |t|
      t.string :lunch_exception_kind
      t.string :lunch_exception_label
      t.string :dinner_exception_kind
      t.string :dinner_exception_label
    end
  end
end
