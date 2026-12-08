class AddAutoPlanEnabledToHouseholdSettings < ActiveRecord::Migration[8.0]
  def change
    add_column :household_settings, :auto_plan_enabled, :boolean, default: true, null: false
  end
end
