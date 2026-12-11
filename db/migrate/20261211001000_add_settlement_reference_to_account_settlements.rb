class AddSettlementReferenceToAccountSettlements < ActiveRecord::Migration[8.0]
  def change
    add_column :account_settlements, :settlement_reference, :string
    add_index :account_settlements, :settlement_reference
  end
end
