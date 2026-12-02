class InventoryAuditItem < ApplicationRecord
  belongs_to :inventory_audit
  belongs_to :producto

  enum :status, {
    exacto: 'exacto',
    faltante: 'faltante',
    sobrante: 'sobrante',
  }, default: :exacto, validate: true

  validates :quantity_difference, numericality: { greater_than_or_equal_to: 0 }
  validates :stock_sistema_momento, numericality: true
  validates :producto_id, uniqueness: { scope: :inventory_audit_id }

  before_validation :normalize_quantity_difference

  private

  def normalize_quantity_difference
    self.quantity_difference = quantity_difference.to_d.abs
    self.quantity_difference = 0.to_d if exacto?
  end
end
