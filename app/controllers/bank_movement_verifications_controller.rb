class BankMovementVerificationsController < ApplicationController
  before_action :require_business
  before_action -> { require_module_access!(:accounts) }
  before_action :ensure_can_upload_movements!, only: %i[create destroy_all update_target_accounts verify_origin verify_origin_all]

  def index
    @imports = BankMovementImport
      .includes(:uploaded_by, bank_movement_verifications: { matched_account_movement: { account: :business } })
      .recent_first
      .limit(50)

    @business_badges_by_id = build_business_badges_by_id
    @bank_accounts_for_targets = Business.order(:id).includes(:accounts).flat_map do |business|
      business.accounts.where(account_type: "bank_account").order(:name).map do |account|
        {
          id: account.id,
          label: "#{business.name} - #{account.name}",
        }
      end
    end
    @target_account_ids = BankMovementVerificationAccount.pluck(:account_id)
  end

  def create
    source_file = params.dig(:bank_movement_import, :source_file)
    if source_file.blank?
      return redirect_to bank_movement_verifications_path, alert: "Selecciona un archivo Excel para importar movimientos."
    end

    unless valid_excel_file?(source_file)
      return redirect_to bank_movement_verifications_path,
                         alert: "Formato no soportado. Carga un archivo .xlsx, .xls o .csv."
    end

    configured_target_ids = BankMovementVerificationAccount.pluck(:account_id)
    if configured_target_ids.blank?
      return redirect_to bank_movement_verifications_path,
                         alert: "Debes establecer al menos una cuenta predeterminada para verificar movimientos."
    end

    selected_target_ids = normalize_selected_target_account_ids(params[:selected_account_ids], configured_target_ids)
    if selected_target_ids.blank?
      return redirect_to bank_movement_verifications_path,
                         alert: "Selecciona al menos una cuenta para verificar los movimientos de esta carga."
    end

    import = BankMovementImport.new(
      source_filename: source_file.original_filename.to_s,
      uploaded_by: Current.user,
    )

    parsed = BankMovements::ExcelStatementParser.new(source_file.tempfile.path).call

    if parsed.rows.blank?
      return redirect_to bank_movement_verifications_path,
                         alert: "No se detectaron movimientos validos en el Excel. Verifica el formato del banco."
    end

    ActiveRecord::Base.transaction do
      import.pages_count = parsed.pages_count
      import.rows_count = parsed.rows.size
      target_scope_note = selected_target_ids.join(",")
      import.notes = "Importado automaticamente desde Excel bancario. [TARGET_ACCOUNTS:#{target_scope_note}]"
      import.save!
      import.source_file.attach(source_file)

      parsed.rows.each_with_index do |row, idx|
        verification = import.bank_movement_verifications.new(
          row_index: idx + 1,
          movement_date: row.fetch(:movement_date),
          description: row.fetch(:description),
          reference: row[:reference],
          amount: row.fetch(:amount),
        )
        verification.resolve_system_match!(account_ids: selected_target_ids)
        verification.save!
      end
    end

    redirect_to bank_movement_verifications_path,
                notice: "Se importaron #{import.rows_count} movimientos desde #{import.source_filename}."
  rescue StandardError => e
    redirect_to bank_movement_verifications_path,
                alert: "No se pudo procesar el archivo Excel: #{e.message}"
  end

  def update_target_accounts
    selected_ids = Array(params[:account_ids]).map(&:to_i).select(&:positive?).uniq
    valid_ids = Account.where(account_type: "bank_account", id: selected_ids).pluck(:id)

    ActiveRecord::Base.transaction do
      BankMovementVerificationAccount.where.not(account_id: valid_ids).delete_all

      valid_ids.each do |account_id|
        BankMovementVerificationAccount.find_or_create_by!(account_id: account_id) do |row|
          row.created_by = current_user
        end
      end
    end

    render json: {
      success: true,
      selected_account_ids: valid_ids,
      selected_count: valid_ids.size,
    }, status: :ok
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def statuses
    verification_ids = Array(params[:ids]).map(&:to_i).select(&:positive?).uniq
    return render json: { success: true, rows: {} }, status: :ok if verification_ids.blank?

    verifications = BankMovementVerification.includes(:bank_movement_import).where(id: verification_ids).index_by(&:id)
    fallback_target_ids = BankMovementVerificationAccount.pluck(:account_id)

    # Reconciles rows that were not matched yet so polling can surface new matches.
    verification_ids.each do |verification_id|
      verification = verifications[verification_id]
      next if verification.blank?

      target_ids_for_verification = target_account_ids_from_import(verification.bank_movement_import)
      target_ids_for_verification = fallback_target_ids if target_ids_for_verification.blank?

      previous_state = [verification.match_status, verification.matched_account_movement_id, verification.match_note.to_s]
      verification.resolve_system_match!(account_ids: target_ids_for_verification)
      current_state = [verification.match_status, verification.matched_account_movement_id, verification.match_note.to_s]
      verification.save! if current_state != previous_state
    end

    hydrated_verifications = BankMovementVerification
      .includes(matched_account_movement: { account: :business })
      .where(id: verification_ids)
      .index_by(&:id)

    business_badges = build_business_badges_by_id

    rows = verification_ids.each_with_object({}) do |verification_id, hash|
      verification = hydrated_verifications[verification_id]
      next if verification.blank?

      row_state = movement_row_state_for(verification.matched_account_movement)
      hash[verification.id] = {
        row_state: row_state,
        has_match: verification.matched_account_movement.present?,
        verified_origin: row_state == "verified_origin",
        locked_for_origin_toggle: row_state == "verified_manual",
        status_badge_html: render_to_string(
          partial: "bank_movement_verifications/match_status_badge",
          formats: [:html],
          locals: { row: verification },
        ),
        system_cell_html: render_to_string(
          partial: "bank_movement_verifications/system_movement_cell",
          formats: [:html],
          locals: { row: verification, business_badges_by_id: business_badges },
        ),
        actions_cell_html: render_to_string(
          partial: "bank_movement_verifications/origin_action_cell",
          formats: [:html],
          locals: { row: verification },
        ),
      }
    end

    render json: { success: true, rows: rows }, status: :ok
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def verify_origin
    verification = BankMovementVerification.find_by(id: params[:id])
    return render json: { success: false, error: "No se encontro el movimiento a verificar." }, status: :not_found if verification.blank?

    movement = verification.matched_account_movement
    return render json: { success: false, error: "Este movimiento no tiene coincidencia en el sistema." }, status: :unprocessable_entity if movement.blank?

    verified_in_origin_directly = movement.verified? && movement.verified_source.to_s != "bank_verification"
    if verified_in_origin_directly
      return render json: {
        success: false,
        error: "Este movimiento ya esta verificado directamente en la cuenta origen.",
        locked_for_origin_toggle: true,
      }, status: :unprocessable_entity
    end

    requested_verified = if params.key?(:verified)
                           ActiveModel::Type::Boolean.new.cast(params[:verified])
                         else
                           !(movement.verified? && movement.verified_source.to_s == "bank_verification")
                         end

    if requested_verified
      movement.update!(verified: true, verified_source: "bank_verification")
    else
      movement.update!(verified: false, verified_source: nil)
    end

    render json: {
      success: true,
      movement_id: movement.id,
      verified: movement.verified?,
      verified_source: movement.verified_source,
      verified_origin: movement.verified? && movement.verified_source.to_s == "bank_verification",
      locked_for_origin_toggle: false,
      row_state: movement_row_state_for(movement),
    }, status: :ok
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def verify_origin_all
    import = BankMovementImport.find_by(id: params[:import_id])
    return render json: { success: false, error: "No se encontro la carga seleccionada." }, status: :not_found if import.blank?

    requested_verified = ActiveModel::Type::Boolean.new.cast(params.fetch(:verified, true))

    verifications = import.bank_movement_verifications.includes(:matched_account_movement)

    movement_by_verification_id = {}
    matched_movements = []
    verifications.each do |verification|
      movement = verification.matched_account_movement
      next if movement.blank?

      movement_by_verification_id[verification.id] = movement
      matched_movements << movement
    end

    unique_movements = matched_movements.uniq(&:id)

    locked_movements = unique_movements.select do |movement|
      movement.verified? && movement.verified_source.to_s != "bank_verification"
    end
    locked_ids = locked_movements.map(&:id)

    updated_count = 0
    skipped_count = 0

    if requested_verified
      updatable_ids = unique_movements.reject { |movement| locked_ids.include?(movement.id) || movement.verified? }.map(&:id)
      skipped_count = unique_movements.size - updatable_ids.size
      if updatable_ids.present?
        updated_count = AccountMovement.where(id: updatable_ids).update_all(
          verified: true,
          verified_source: "bank_verification",
          updated_at: Time.current,
        )
      end
    else
      updatable_ids = unique_movements.select { |movement| movement.verified? && movement.verified_source.to_s == "bank_verification" }.map(&:id)
      skipped_count = unique_movements.size - updatable_ids.size
      if updatable_ids.present?
        updated_count = AccountMovement.where(id: updatable_ids).update_all(
          verified: false,
          verified_source: nil,
          updated_at: Time.current,
        )
      end
    end

    refreshed_movements = AccountMovement.where(id: unique_movements.map(&:id)).index_by(&:id)
    rows = verifications.each_with_object({}) do |verification, hash|
      movement = movement_by_verification_id[verification.id]
      row_state = movement_row_state_for(refreshed_movements[movement&.id])
      hash[verification.id] = {
        row_state: row_state,
        verified_origin: row_state == "verified_origin",
        locked_for_origin_toggle: row_state == "verified_manual",
      }
    end

    render json: {
      success: true,
      updated_count: updated_count,
      skipped_count: skipped_count,
      requested_verified: requested_verified,
      rows: rows,
    }, status: :ok
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def destroy_all
    imports_scope = BankMovementImport.all
    imports_count = imports_scope.count

    if imports_count.zero?
      return redirect_to bank_movement_verifications_path, alert: "No hay movimientos por verificar para limpiar."
    end

    imports_scope.find_each do |import|
      import.destroy!
    end

    redirect_to bank_movement_verifications_path,
                notice: "Se limpiaron #{imports_count} carga(s) de movimientos por verificar."
  rescue StandardError => e
    redirect_to bank_movement_verifications_path,
                alert: "No se pudieron limpiar los movimientos: #{e.message}"
  end

  private

  def require_business
    return if current_business.present?

    redirect_to businesses_path, alert: "Selecciona un negocio para continuar."
  end

  def ensure_can_upload_movements!
    return if current_user_admin?

    deny_access("Solo el administrador puede cargar movimientos bancarios.")
  end

  def valid_excel_file?(source_file)
    extension = File.extname(source_file.original_filename.to_s).downcase
    %w[.xlsx .xls .csv].include?(extension)
  end

  def normalize_selected_target_account_ids(raw_values, allowed_ids)
    selected_ids = Array(raw_values).map(&:to_i).select(&:positive?).uniq
    return [] if selected_ids.blank?

    selected_ids & allowed_ids
  end

  def build_business_badges_by_id
    Business.order(:id).select(:id, :name).each_with_index.each_with_object({}) do |(business, idx), hash|
      rank = idx + 1
      badge = case rank
              when 1
                { label: business.name.to_s.presence || "Negocio ##{business.id}", class_name: "bg-cyan-100 text-cyan-700 ring-cyan-200" }
              when 2
                { label: business.name.to_s.presence || "Negocio ##{business.id}", class_name: "bg-amber-100 text-amber-700 ring-amber-200" }
              else
                { label: business.name.to_s.presence || "Negocio ##{business.id}", class_name: "bg-violet-100 text-violet-700 ring-violet-200" }
              end

      hash[business.id] = badge
    end
  end

  def movement_row_state_for(movement)
    return "pending" if movement.blank?
    return "verified_origin" if movement.verified? && movement.verified_source.to_s == "bank_verification"
    return "verified_manual" if movement.verified?

    "pending"
  end

  def target_account_ids_from_import(import)
    note = import&.notes.to_s
    match = note.match(/\[TARGET_ACCOUNTS:([^\]]+)\]/)
    return [] if match.blank?

    match[1].to_s.split(",").map(&:to_i).select(&:positive?).uniq
  end
end