class DropMealPlanHistories < ActiveRecord::Migration[8.0]
  def change
    drop_table :meal_plan_histories do |t|
      t.integer :year, null: false
      t.integer :week_number, null: false
      t.date :week_start_date, null: false
      t.date :week_end_date, null: false
      t.jsonb :plan_snapshot, default: [], null: false
      t.string :source, default: "manual", null: false
      t.string :notes
      t.timestamps
      t.index [ :year, :week_number ], unique: true
    end
  end
end
