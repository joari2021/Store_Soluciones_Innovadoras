module ApplicationHelper
  include Pagy::Frontend

  TAB_MODULE_TITLES = [
    [/\/dashboard/, 'Dashboard'],
    [/\/ventas\/historial/, 'Historial de Ventas'],
    [/\/ventas\/\d+(\/|$)/, 'Historial de Ventas'],
    [/\/ventas/, 'Ventas'],
    [/\/inventarios/, 'Auditoria'],
    [/\/cierres-turno/, 'Cierres de Turno'],
    [/\/productos/, 'Productos'],
    [/\/catalogo/, 'Catalogo'],
    [/\/services/, 'Servicios'],
    [/\/descuentos-programados/, 'Descuentos'],
    [/\/deudas/, 'Deudas'],
    [/\/expenses|\/gastos/, 'Gastos'],
    [/\/loss_recoveries|\/recuperacion-perdidas/, 'Recuperacion'],
    [/\/cuentas/, 'Cuentas'],
    [/\/facturas|\/facturas-compra/, 'Facturas de Compra'],
    [/\/suppliers/, 'Proveedores'],
    [/\/clientes/, 'Clientes'],
    [/\/tasa_cambios/, 'Tasas de Divisas'],
    [/\/venta_eliminadas|\/metricas/, 'Metricas'],
    [/\/configuracion/, 'Configuracion'],
    [/\/negocios/, 'Negocios']
  ].freeze

  def truncated_name(name, length = 20, omission = '...')
    if name.length > length
      "#{name[0, length]}#{omission}"
    else
      name
    end
  end

  def application_tab_title
    custom_title = content_for?(:page_title) ? content_for(:page_title) : nil
    return custom_title if custom_title.present?

    business_initials = business_name_initials(current_business&.name)
    module_title = parent_module_title_from_path(request&.path)

    [business_initials, module_title].compact.reject(&:blank?).join(' | ').presence || 'Innova Business'
  end

  def format_money(value, unit: '', precision: 2)
    number_to_currency(
      value || 0,
      unit: unit,
      precision: precision,
      separator: ',',
      delimiter: '.',
      format: unit.present? ? "%u\u00A0%n" : '%n'
    )
  end

  def format_quantity(value, precision: 2)
    number_with_precision(
      value || 0,
      precision: precision,
      separator: ',',
      delimiter: '.',
      strip_insignificant_zeros: true
    )
  end

  def format_sale_item_quantity(value, producto: nil)
    is_kg = producto.respond_to?(:kg?) && producto.kg?

    number_with_precision(
      value || 0,
      precision: is_kg ? 3 : 2,
      separator: ',',
      delimiter: '.',
      strip_insignificant_zeros: !is_kg
    )
  end

  def account_movement_display_description(movement)
    description = movement.description.to_s.strip
    return 'Sin descripción' if description.blank?

    formatted_debt_description = normalize_debt_movement_description(movement)
    return formatted_debt_description if formatted_debt_description.present?

    cleaned = strip_internal_metadata_tags(description)
          .gsub(/\s*-\s*Ref\s+[^\s\]]+/i, '')
    if description.match?(/CAMBIO_EFECTIVO/i) || description.match?(/cambio de efectivo/i)
      cleaned = cleaned.gsub(/\s*#\d+\b/, '')
    end
    cleaned = cleaned.gsub(/\s{2,}/, ' ').strip
    turno_match = cleaned.match(/^(.*\bcierre de turno\b)/i)
    return turno_match[1].strip if turno_match.present?

    cleaned
  end

  def expense_display_description(expense)
    text = expense&.description.to_s.strip
    return 'Sin descripcion' if text.blank?

    strip_internal_metadata_tags(text).presence || 'Sin descripcion'
  end

  def account_movement_reference(movement)
    movement.reference.to_s.strip.presence || extract_movement_reference(movement.description)
  end

  def account_movement_source_link_data(movement)
    description = movement.description.to_s
    return nil if description.blank?

    if (cambio_id = extract_movement_source_id(description, 'CAMBIO_EFECTIVO')).present?
      cambio = current_business&.cambio_efectivos&.select(:id)&.find_by(id: cambio_id)
      return { label: 'Ver historial de ventas', path: historial_ventas_path } if cambio.present?
    end

    if (related_movement_id = extract_movement_source_id(description, 'AM')).present?
      related_movement = AccountMovement
                         .joins(:account)
                         .where(id: related_movement_id, accounts: { business_id: current_business&.id })
                         .select(:id, :account_id)
                         .first

      if related_movement.present?
        return {
          label: 'Ver movimiento relacionado',
          path: account_path(related_movement.account_id, movement_id: related_movement.id)
        }
      end
    end

    if (related_account_id = extract_movement_source_id(description, 'ACCOUNT')).present?
      related_account = current_business&.accounts&.select(:id)&.find_by(id: related_account_id)
      return { label: 'Ver cuenta relacionada', path: account_path(related_account) } if related_account.present?
    end

    if (cash_shift_id = extract_movement_source_id(description, 'CASH_SHIFT')).present?
      cash_shift = current_business&.cash_shifts&.select(:id)&.find_by(id: cash_shift_id)
      return { label: 'Ver turno', path: cash_shift_path(cash_shift) } if cash_shift.present?
    end

    if (debt_id = debt_source_id_for_description(description)).present?
      debt = current_business&.debts&.find_by(id: debt_id)
      if debt.present?
        if debt.service_cost_record? || description.match?(/\[SERVICE_COST\]/i)
          return {
            label: 'Ver registro de costo',
            path: pending_cost_detail_services_path(debt_id: debt.id)
          }
        end

        return { label: 'Ver registro de deuda', path: debt_path(debt) }
      end
    end

    if (sale_id = extract_movement_source_id(description, 'VENTA')).present?
      sale = current_business&.ventas&.select(:id)&.find_by(id: sale_id)
      return { label: 'Ver venta', path: venta_path(sale) } if sale.present?
    end

    invoice_id = extract_movement_source_id(description, 'FACTURA_COMPRA') ||
                 extract_movement_source_id(description, 'PURCHASE_INVOICE')
    if invoice_id.present?
      invoice = current_business&.purchase_invoices&.select(:id)&.find_by(id: invoice_id)
      return { label: 'Ver factura', path: purchase_invoice_path(invoice) } if invoice.present?
    end

    if (expense_id = extract_movement_source_id(description, 'GASTO')).present?
      expense = current_business&.expenses&.select(:id)&.find_by(id: expense_id)
      return { label: 'Ver gasto', path: expense_path(expense) } if expense.present?
    end

    nil
  end

  def manual_account_movement_editable?(movement)
    return false if movement.blank?
    return false if movement.account_settlement_id.present? || movement.cambio_efectivo_id.present?

    description = movement.description.to_s
    !description.match?(/\[(?:DEBT|DP|VENTA|VENTA_DRAFT|FACTURA_COMPRA|PURCHASE_INVOICE|GASTO|ACCOUNT|AM|CASH_SHIFT|CAMBIO_EFECTIVO):\d+\]/i)
  end

  def debt_display_description(value)
    raw_description = value.to_s.strip
    return 'Deuda sin descripcion' if raw_description.blank?

    if raw_description.match?(/\ACuota\s+Cashea\b/i)
      cleaned_cashea = raw_description
                      .gsub(/\s+pendiente\s+venta\s+#\d+\s*-?/i, ' ')
                      .gsub(/\s*\[(?:VENTA):\d+\]/i, '')
                      .gsub(/\s*\[CASHEA\]/i, '')
                      .gsub(/\s*\[CASHEA_USER_FINANCING\]/i, '')
                      .gsub(/\s*\[CASHEA_USER_FINANCING_ID:[^\]]+\]/i, '')
      return cleaned_cashea.gsub(/\s{2,}/, ' ').strip.presence || 'Deuda sin descripcion'
    end

    cleaned = raw_description
              .gsub(/\s*\[(?:VENTA):\d+\]/i, '')
              .gsub(/\s*\[(?:CLIENTE_DUENO):[^\]]+\]/i, '')
              .gsub(/\s*\[(?:FACTURA_COMPRA|FACTURA_COMPRA_MIRROR):\d+\]/i, '')
              .gsub(/\s*\[IC_MIRROR\]/i, '')
              .gsub(/\s*\[CASHEA_USER_FINANCING\]/i, '')
              .gsub(/\s*\[CASHEA_USER_FINANCING_ID:[^\]]+\]/i, '')
    cleaned.gsub(/\s{2,}/, ' ').strip.presence || 'Deuda sin descripcion'
  end

  def debt_display_description_with_source_link(value)
    description_text = debt_display_description(value)
    source_link = debt_invoice_link_data(value)
    return description_text if source_link.blank?

    description_text = description_text
                       .sub(/\s+factura(?:\s+inter-empresa)?\s+#?[A-Za-z0-9\-]+/i, '')
                       .gsub(/\s{2,}/, ' ')
                       .strip
    description_text = 'Deuda asociada' if description_text.blank?

    link_node = link_to(
      "(Factura ##{source_link[:invoice_id]})",
      source_link[:path],
      class: 'font-semibold text-sky-700 underline decoration-sky-300 underline-offset-2 hover:text-sky-800',
      data: { turbo_frame: '_top' }
    )

    safe_join([ERB::Util.html_escape(description_text), ' ', link_node])
  end

  def debt_source_link_data(debt)
    description = debt&.description.to_s
    return nil if description.blank?

    sale_id = extract_movement_source_id(description, 'VENTA')
    return nil if sale_id.blank?

    {
      label: "Ver venta ##{sale_id}",
      path: venta_path(sale_id)
    }
  end

  def debt_source_sale_id(debt)
    direct_sale_id = debt&.venta_id
    return direct_sale_id.to_i if direct_sale_id.present?

    description = debt&.description.to_s
    return nil if description.blank?

    tagged_sale_id = extract_movement_source_id(description, 'VENTA')
    tagged_sale_id.presence&.to_i
  end

  def debt_invoice_link_data(value)
    description = value.to_s
    return nil if description.blank?

    invoice_id = extract_movement_source_id(description, 'FACTURA_COMPRA') ||
                 extract_movement_source_id(description, 'FACTURA_COMPRA_MIRROR') ||
                 extract_movement_source_id(description, 'PURCHASE_INVOICE')
    return nil if invoice_id.blank?

    {
      invoice_id: invoice_id.to_i,
      path: purchase_invoice_path(invoice_id)
    }
  end

  def format_sale_line_item_name(product:, base_name:, variation_name: nil)
    resolved_name = if product.present?
                      product.descripcion.to_s.strip.presence
                    end
    resolved_name ||= base_name.to_s.strip.presence
    resolved_name ||= 'Producto'

    # Normalize legacy snapshots so we only re-append the suffix that applies today.
    resolved_name = resolved_name.gsub(/\s*\(unidad\)\s*\z/i, '').strip
    resolved_name = resolved_name.gsub(/\s*\(pack\s+de\s+\d+\s+unid(?:s)?\)\s*\z/i, '').strip

    normalized_variation = normalized_relevant_variation_name(variation_name)
    if normalized_variation.present?
      resolved_name = "#{resolved_name} #{normalized_variation}"
    end

    if product.respond_to?(:pack?) && product.pack?
      units_per_pack = product.cant_presentation.to_i
      units_per_pack = 1 if units_per_pack <= 0
      resolved_name = "#{resolved_name} (pack de #{units_per_pack} unids)"
    end

    resolved_name.squish
  end

  def normalized_relevant_variation_name(value)
    label = value.to_s.strip
    return nil if label.blank?

    normalized = I18n.transliterate(label).downcase
    return nil if normalized == 'unica'

    label
  end

  private

  def business_name_initials(name)
    words = name.to_s.scan(/\p{Alnum}+/)
    initials = words.filter_map { |word| word[0]&.upcase }.join
    initials.presence || 'IB'
  end

  def parent_module_title_from_path(path)
    normalized_path = path.to_s
    return nil if normalized_path.blank?

    TAB_MODULE_TITLES.each do |pattern, label|
      return label if normalized_path.match?(pattern)
    end

    nil
  end

  def strip_internal_metadata_tags(text)
    text.to_s
        .gsub(/\s*\[(?:DEBT|DP|VENTA|VENTA_DRAFT|FACTURA_COMPRA|FACTURA_COMPRA_MIRROR|PURCHASE_INVOICE|GASTO|ACCOUNT|AM|CASH_SHIFT|CAMBIO_EFECTIVO|MOV_PAGO):\d+\]/i, '')
        .gsub(/\s*\[(?:FACTURA_COMPRA_COMISION|IC_MIRROR|COMMISSION)\]/i, '')
        .gsub(/\s*\[LINE:[^\]]+\]/i, '')
        .gsub(/\s{2,}/, ' ')
        .strip
  end

  def normalize_debt_movement_description(movement)
    description = movement.description.to_s
    action = detect_debt_movement_action(description)
    return nil if action.blank?

    payment = debt_payment_from_description(description)
    debt = payment&.debt || debt_from_description(description)
    return nil if debt.blank?

    cliente_name = debt.counterparty_display_name.to_s.strip.presence || 'Sin cliente'
    debt_description = if payment&.excess_payment?
                         'Excedente'
                       else
                         debt_display_description(debt.description)
                       end
    reference = account_movement_reference(movement)

    base = "#{action}: #{cliente_name} (#{debt_description})"
    return base if reference.blank?

    "#{base} - Ref #{reference}"
  end

  def detect_debt_movement_action(description)
    return 'Cobro de deuda' if description.to_s.match?(/\bCobro\s+(?:de\s+)?deuda\b/i)
    return 'Pago de deuda' if description.to_s.match?(/\bPago\s+(?:de\s+)?deuda\b/i)
    return 'Prestamo deuda' if description.to_s.match?(/\bPrestamo\s+deuda\b/i)

    nil
  end

  def extract_movement_reference(description)
    match = description.to_s.match(/(?:-|\s)Ref\s+([^\s\]]+)/i)
    match&.captures&.first
  end

  def debt_from_description(description)
    debt_id = debt_source_id_for_description(description)
    return nil if debt_id.blank?

    @movement_debt_cache ||= {}
    @movement_debt_cache[debt_id] ||= current_business&.debts&.find_by(id: debt_id)
  end

  def debt_source_id_for_description(description)
    direct_debt_id = extract_movement_source_id(description, 'DEBT')
    return direct_debt_id if direct_debt_id.present?

    payment = debt_payment_from_description(description)
    payment&.debt_id
  end

  def debt_payment_from_description(description)
    payment_id = extract_movement_source_id(description, 'DP')
    return nil if payment_id.blank?

    @movement_payment_cache ||= {}
    return @movement_payment_cache[payment_id] if @movement_payment_cache.key?(payment_id)

    @movement_payment_cache[payment_id] = DebtPayment
                                          .joins(:debt)
                                          .includes(:debt)
                                          .where(id: payment_id, debts: { business_id: current_business&.id })
                                          .first
  end

  def extract_movement_source_id(description, tag)
    match = description.to_s.match(/\[#{Regexp.escape(tag)}:(\d+)\]/i)
    match&.captures&.first&.to_i
  end
end
