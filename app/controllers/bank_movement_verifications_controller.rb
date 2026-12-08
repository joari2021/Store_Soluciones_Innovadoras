class BankMovementVerificationsController < ApplicationController
  before_action :require_business
  before_action -> { require_module_access!(:accounts) }
  before_action :ensure_can_upload_movements!, only: %i[create destroy_all]

  def index
    @imports = BankMovementImport
      .includes(:uploaded_by, bank_movement_verifications: { matched_account_movement: { account: :business } })
      .recent_first
      .limit(50)

    @business_badges_by_id = build_business_badges_by_id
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
      import.notes = "Importado automaticamente desde Excel bancario."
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
        verification.resolve_system_match!
        verification.save!
      end
    end

    redirect_to bank_movement_verifications_path,
                notice: "Se importaron #{import.rows_count} movimientos desde #{import.source_filename}."
  rescue StandardError => e
    redirect_to bank_movement_verifications_path,
                alert: "No se pudo procesar el archivo Excel: #{e.message}"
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
end