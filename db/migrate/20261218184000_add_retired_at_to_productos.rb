class AddRetiredAtToProductos < ActiveRecord::Migration[7.1]
  def change
    add_column :productos, :retired_at, :datetime
    add_index :productos, :retired_at
  end
end
