class CreatePantryItems < ActiveRecord::Migration[8.0]
  def change
    create_table :pantry_items do |t|
      t.string :name, null: false
      t.string :stock_status, null: false, default: "in_stock"
      t.string :stock_quantity
      t.string :notes
      t.datetime :stock_updated_at

      t.timestamps
    end

    add_index :pantry_items, "LOWER(name)", unique: true, name: "index_pantry_items_on_lower_name"
    add_index :pantry_items, :stock_status
  end
end
