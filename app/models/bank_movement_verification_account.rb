class BankMovementVerificationAccount < ApplicationRecord
  belongs_to :account
  belongs_to :created_by, class_name: "User", optional: true

  validates :account_id, uniqueness: true

  scope :with_bank_accounts, -> { joins(:account).where(accounts: { account_type: "bank_account" }) }
  scope :recent_first, -> { order(created_at: :desc) }
end
