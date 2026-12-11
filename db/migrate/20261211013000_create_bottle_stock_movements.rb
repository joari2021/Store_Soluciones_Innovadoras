class CreateBottleStockMovements < ActiveRecord::Migration[8.0]
  def change
    create_table :bottle_stock_movements do |t|
      t.references :business, null: false, foreign_key: true
      t.references :producto, null: false, foreign_key: true
      t.references :product_variation, null: true, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.string :movement_kind, null: false
      t.decimal :quantity, precision: 12, scale: 3, null: false
      t.text :reason, null: false
      t.jsonb :stock_lot_breakdown, default: [], null: false
      t.datetime :occurred_at, null: false

      t.timestamps
    end

    add_index :bottle_stock_movements, [:business_id, :created_at], name: "index_bottle_stock_movements_on_business_and_created_at"
    add_index :bottle_stock_movements, :movement_kind
  end
end
