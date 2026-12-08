# Creates shopping_list_checkoffs to persist per-week ingredient check-offs in PostgreSQL
# for real-time household sync across devices with LWW conflict resolution.
class CreateShoppingListCheckoffs < ActiveRecord::Migration[8.0]
  def change
    create_table :shopping_list_checkoffs do |t|
      t.string :week_key, null: false
      t.references :ingredient, null: false, foreign_key: { on_delete: :cascade }
      t.boolean :checked, null: false, default: false
      t.datetime :client_updated_at, null: false

      t.timestamps
    end

    add_index :shopping_list_checkoffs, [ :week_key, :ingredient_id ], unique: true
    add_index :shopping_list_checkoffs, [ :week_key, :updated_at ]
  end
end
