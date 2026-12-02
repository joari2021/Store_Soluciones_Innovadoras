class InventoryAudit < ApplicationRecord
  belongs_to :business
  belongs_to :user, optional: true

  has_many :inventory_audit_items, dependent: :destroy

  enum :status, {
    in_progress: 'in_progress',
    finished: 'finished',
  }, default: :in_progress, validate: true

  validates :started_at, presence: true

  before_validation :ensure_started_at

  private

  def ensure_started_at
    self.started_at ||= Time.current
  end
end
