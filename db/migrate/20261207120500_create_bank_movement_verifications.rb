class CreateBankMovementVerifications < ActiveRecord::Migration[8.0]
  def change
    create_table :bank_movement_imports do |t|
      t.references :uploaded_by, foreign_key: { to_table: :users }
      t.string :source_filename, null: false
      t.integer :pages_count, null: false, default: 0
      t.integer :rows_count, null: false, default: 0
      t.text :notes

      t.timestamps
    end

    create_table :bank_movement_verifications do |t|
      t.references :bank_movement_import, null: false, foreign_key: true
      t.references :matched_account_movement, foreign_key: { to_table: :account_movements }
      t.integer :row_index, null: false
      t.date :movement_date, null: false
      t.text :description, null: false
      t.string :reference
      t.decimal :amount, precision: 14, scale: 2, null: false
      t.string :match_status, null: false, default: "pending"
      t.text :match_note
      t.string :row_fingerprint, null: false

      t.timestamps
    end

    add_index :bank_movement_verifications, [:bank_movement_import_id, :row_index], unique: true, name: "index_bmv_on_import_and_row"
    add_index :bank_movement_verifications, [:bank_movement_import_id, :row_fingerprint], unique: true, name: "index_bmv_on_import_and_fingerprint"
    add_index :bank_movement_verifications, :match_status
    add_index :bank_movement_verifications, :movement_date
    add_index :bank_movement_verifications, :reference
  end
end