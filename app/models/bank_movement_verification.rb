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
    base_scope = AccountMovement.where(occurred_at: movement_date.beginning_of_day..movement_date.end_of_day)
    base_scope = base_scope.where(movement_kind: amount.to_d.negative? ? "expense" : "income")
    account_ids = Array(account_ids).map(&:to_i).select(&:positive?).uniq
    base_scope = base_scope.where(account_id: account_ids) if account_ids.present?

    normalized_reference = normalized_reference_value(reference)
    reference_last_four = reference_last_four_value(normalized_reference)

    candidates = base_scope.where(amount: amount.to_d.abs)
    candidates = candidates.none if reference_last_four.blank?
    candidates = candidates.where(reference: [normalized_reference, reference_last_four].compact.uniq) if reference_last_four.present?

    if candidates.count == 1
      self.matched_account_movement = candidates.first
      self.match_status = "matched"
      self.match_note = "Coincidencia exacta por fecha, monto y referencia."
      return
    end

    if candidates.count > 1
      self.matched_account_movement = nil
      self.match_status = "multiple_matches"
      self.match_note = "Hay mas de un movimiento del sistema con misma fecha, monto y referencia."
      return
    end

    self.matched_account_movement = nil
    self.match_status = "unmatched"
    self.match_note = suggestion_note_for(base_scope: base_scope, reference_last_four: reference_last_four)
  end

  private

  def normalize_reference
    self.reference = normalized_reference_value(reference)
  end

  def normalized_reference_value(value)
    raw_value = value.to_s.strip
    return nil if raw_value.blank?

    digits_only = raw_value.gsub(/\D/, "")
    if digits_only.present? && digits_only.length <= 3
      return digits_only.rjust(4, "0")
    end

    raw_value
  end

  def reference_last_four_value(value)
    digits = value.to_s.gsub(/\D/, "")
    return nil if digits.length < 4

    digits[-4, 4]
  end

  def suggestion_note_for(base_scope:, reference_last_four:)
    amount_matches = base_scope.where(amount: amount.to_d.abs)

    if reference_last_four.blank?
      return "Sin coincidencia exacta: falta referencia valida (4 digitos) para conciliar por fecha, monto y referencia."
    end

    reference_matches = base_scope.where(reference: reference_last_four)
    reference_match_amounts = reference_matches.distinct.order(:amount).limit(3).pluck(:amount)
    amount_match_references = amount_matches.where.not(reference: [nil, ""]).distinct.order(:reference).limit(3).pluck(:reference)

    if amount_matches.exists? && reference_matches.exists?
      return "Sin coincidencia exacta: existe mismo monto con referencia distinta y tambien misma referencia (ultimos 4) con monto diferente."
    end

    if amount_matches.exists?
      refs_text = amount_match_references.map(&:to_s).reject(&:blank?).join(", ")
      refs_suffix = refs_text.present? ? " Referencias detectadas: #{refs_text}." : ""
      return "Sin coincidencia exacta: existe mismo monto en la fecha pero con referencia distinta.#{refs_suffix}"
    end

    if reference_matches.exists?
      amounts_text = reference_match_amounts.map { |value| value.to_d.to_s("F") }.join(", ")
      amounts_suffix = amounts_text.present? ? " Montos detectados: #{amounts_text}." : ""
      return "Sin coincidencia exacta: existe misma referencia (ultimos 4) en la fecha pero con monto diferente.#{amounts_suffix}"
    end

    "No se encontro coincidencia exacta por fecha, monto y referencia."
  end

  def generate_row_fingerprint
    payload = [movement_date&.iso8601, description.to_s.squish.downcase, reference.to_s.downcase, amount.to_d.to_s("F")].join("|")
    self.row_fingerprint = Digest::SHA256.hexdigest(payload)
  end
end