class BankMovementImport < ApplicationRecord
  belongs_to :uploaded_by, class_name: "User", optional: true
  has_many :bank_movement_verifications, dependent: :destroy

  has_one_attached :source_file
  has_one_attached :source_pdf

  validates :source_filename, presence: true
  validates :pages_count, numericality: { greater_than_or_equal_to: 0 }
  validates :rows_count, numericality: { greater_than_or_equal_to: 0 }

  scope :recent_first, -> { order(created_at: :desc) }
end