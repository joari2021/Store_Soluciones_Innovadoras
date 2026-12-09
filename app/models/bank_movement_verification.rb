require "digest"

class BankMovementVerification < ApplicationRecord
  MATCH_STATUSES = {
    "pending" => "Pendiente",
    "matched" => "Conciliado",
    "unmatched" => "Sin coincidencia",
    "multiple_matches" => "Multiples coincidencias",
  }.freeze

  belongs_to :bank_movement_import
  belongs_to :matched_account_movement, class_name: "AccountMovement", optional: true

  validates :row_index, presence: true, numericality: { greater_than: 0 }
  validates :movement_date, :description, presence: true
  validates :amount, presence: true, numericality: { other_than: 0 }
  validates :match_status, inclusion: { in: MATCH_STATUSES.keys }
  validates :row_fingerprint, presence: true

  before_validation :normalize_reference
  before_validation :generate_row_fingerprint, on: :create

  scope :recent_first, -> { order(movement_date: :desc, row_index: :asc) }

  def amount_sign
    amount.to_d.negative? ? "debit" : "credit"
  end

  def match_status_label
    MATCH_STATUSES[match_status] || match_status.to_s.humanize
  end

  def resolve_system_match!(account_ids: nil)
    candidates = AccountMovement.where(occurred_at: movement_date.beginning_of_day..movement_date.end_of_day)
    candidates = candidates.where(movement_kind: amount.to_d.negative? ? "expense" : "income")
    candidates = candidates.where(amount: amount.to_d.abs)
    account_ids = Array(account_ids).map(&:to_i).select(&:positive?).uniq
    candidates = candidates.where(account_id: account_ids) if account_ids.present?

    if reference.present?
      normalized_reference = reference.to_s
      last_four = normalized_reference.gsub(/\D/, "")[-4, 4]

      exact = candidates.where(reference: normalized_reference)
      exact = exact.or(candidates.where(reference: last_four)) if last_four.present? && last_four != normalized_reference
      candidates = exact if exact.exists?
    end

    if candidates.count == 1
      self.matched_account_movement = candidates.first
      self.match_status = "matched"
      self.match_note = "Coincidencia exacta por fecha y monto."
    elsif candidates.count > 1
      self.matched_account_movement = nil
      self.match_status = "multiple_matches"
      self.match_note = "Hay mas de un movimiento del sistema con mismo monto y fecha."
    else
      self.matched_account_movement = nil
      self.match_status = "unmatched"
      self.match_note = "No se encontro coincidencia en movimientos del sistema."
    end
  end

  private

  def normalize_reference
    self.reference = reference.to_s.strip.presence
  end

  def generate_row_fingerprint
    payload = [movement_date&.iso8601, description.to_s.squish.downcase, reference.to_s.downcase, amount.to_d.to_s("F")].join("|")
    self.row_fingerprint = Digest::SHA256.hexdigest(payload)
  end
end