class CreateInventoryAuditItems < ActiveRecord::Migration[7.1]
  def change
    create_table :inventory_audit_items do |t|
      t.references :inventory_audit, null: false, foreign_key: true
      t.references :producto, null: false, foreign_key: true
      t.string :status, null: false, default: 'exacto'
      t.decimal :stock_sistema_momento, precision: 14, scale: 4, null: false, default: 0
      t.decimal :quantity_difference, precision: 14, scale: 2, null: false, default: 0
      t.datetime :audited_at

      t.timestamps
    end

    add_index :inventory_audit_items, [:inventory_audit_id, :producto_id], unique: true, name: 'idx_inventory_audit_items_unique_product_per_audit'
    add_index :inventory_audit_items, [:inventory_audit_id, :status], name: 'idx_inventory_audit_items_audit_status'
  end
end
