class CreateInventoryAudits < ActiveRecord::Migration[7.1]
  def change
    create_table :inventory_audits do |t|
      t.references :business, null: false, foreign_key: true
      t.references :user, foreign_key: true
      t.string :status, null: false, default: 'in_progress'
      t.datetime :started_at, null: false
      t.datetime :finished_at

      t.timestamps
    end

    add_index :inventory_audits, [:business_id, :status], name: 'idx_inventory_audits_business_status'
    add_index :inventory_audits, [:business_id, :started_at], name: 'idx_inventory_audits_business_started_at'
  end
end
