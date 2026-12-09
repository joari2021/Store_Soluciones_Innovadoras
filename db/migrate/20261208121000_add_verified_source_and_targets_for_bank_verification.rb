class AddVerifiedSourceAndTargetsForBankVerification < ActiveRecord::Migration[8.0]
  def change
    add_column :account_movements, :verified_source, :string

    reversible do |dir|
      dir.up do
        execute <<~SQL.squish
          UPDATE account_movements
          SET verified_source = 'manual'
          WHERE verified = TRUE AND (verified_source IS NULL OR verified_source = '')
        SQL
      end
    end

    create_table :bank_movement_verification_accounts do |t|
      t.references :account, null: false, foreign_key: true
      t.references :created_by, foreign_key: { to_table: :users }

      t.timestamps
    end

    add_index :bank_movement_verification_accounts, :account_id, unique: true, name: "index_bmva_on_account_id_unique"
  end
end
