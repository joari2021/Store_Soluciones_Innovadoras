class LossRecoveriesController < ApplicationController
  REPLENISHMENT_LOT_PREFIX = 'Lote de reposicion por sobrante [RECUPERACION]'.freeze
  STOCK_EXCHANGE_LOT_PREFIX = 'Lote de intercambio de existencias [RECUPERACION]'.freeze
  RECOVERY_INVOICE_RESTORE_LOT_PREFIX = 'Lote de restauracion por eliminar factura [RECUPERACION]'.freeze
  RECOVERY_INVOICE_PRODUCTS_PER_PAGE = 40

  before_action :require_business
  before_action :require_admin
  before_action :load_setting
  helper_method :normalized_products_per_page, :normalized_products_page, :recovery_invoice_product_payload

  def index
    @recent_entries = current_business.loss_recovery_entries.includes(:venta, :account).order(occurred_at: :desc).limit(20)
    @summary = loss_recovery_summary
    @exchange_products = exchange_products_scope.limit(700)
  end

  def create_stock_exchange
    source_id = stock_exchange_params[:source_producto_id].to_i
    target_id = stock_exchange_params[:target_producto_id].to_i

    if source_id <= 0 || target_id <= 0
      return render_stock_exchange_error('Debes seleccionar producto origen y producto destino.')
    end

    if source_id == target_id
      return render_stock_exchange_error('Debes seleccionar productos diferentes para realizar el intercambio.')
    end

    source_producto = operational_loss_recovery_products_scope.find_by(id: source_id)
    target_producto = operational_loss_recovery_products_scope.find_by(id: target_id)

    return render_stock_exchange_error('Producto origen no encontrado.') if source_producto.blank?
    return render_stock_exchange_error('Producto destino no encontrado.') if target_producto.blank?

    source_variation = unique_variation_for_stock_exchange!(source_producto, role_name: 'origen')
    target_variation = unique_variation_for_stock_exchange!(target_producto, role_name: 'destino')

    quantity = parse_decimal(stock_exchange_params[:quantity]).to_d.round(3)
    return render_stock_exchange_error('La cantidad debe ser mayor a cero.') unless quantity.positive?

    source_available = source_producto.total_quantity.to_d.round(3)
    if source_available < quantity
      return render_stock_exchange_error('La cantidad supera la existencia disponible del producto origen.')
    end

    occurred_on = parse_filter_date(stock_exchange_params[:occurred_on]) || Time.current.in_time_zone('America/Caracas').to_date
    exchange_token = SecureRandom.hex(6).upcase

    ActiveRecord::Base.transaction do
      source_breakdown = source_producto.consume_variation_stock_with_breakdown!(variation_id: source_variation.id, quantity_units: quantity)

      create_stock_exchange_lot!(
        producto: target_producto,
        variation: target_variation,
        quantity: quantity,
        unit_cost_usd: average_cost_for_stock_exchange(source_breakdown),
        occurred_on: occurred_on,
        description: build_stock_exchange_lot_description(
          exchange_token: exchange_token,
          source_producto: source_producto,
          target_producto: target_producto,
          quantity: quantity
        )
      )
    end

    source_producto.reload
    target_producto.reload

    success_message = "Intercambio registrado: #{source_producto.descripcion} ↔ #{target_producto.descripcion}."
    respond_to do |format|
      format.html { redirect_to loss_recoveries_path, notice: success_message }
      format.json do
        render json: {
          success: true,
          message: success_message,
          exchange_token: exchange_token,
          quantity: quantity.to_s('F'),
          source_product_id: source_producto.id,
          target_product_id: target_producto.id,
          source_total_after: source_producto.total_quantity.to_d.to_s('F'),
          target_total_after: target_producto.total_quantity.to_d.to_s('F'),
        }, status: :ok
      end
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    render_stock_exchange_error(e.message)
  end

  def exchange_history
    @from = parse_filter_date(params[:from])
    @to = parse_filter_date(params[:to])

    scope = stock_exchange_lots_scope.order(purchased_at: :desc, created_at: :desc)

    if @from.present?
      scope = scope.where("stock_lots.purchased_at >= ?", @from.in_time_zone.beginning_of_day)
    end

    if @to.present?
      scope = scope.where("stock_lots.purchased_at <= ?", @to.in_time_zone.end_of_day)
    end

    lots = scope.limit(1200).to_a
    product_ids = []
    user_ids = []
    grouped = Hash.new { |hash, key| hash[key] = [] }

    lots.each do |lot|
      metadata = stock_exchange_metadata_for(lot.description.to_s)
      next if metadata.blank?

      product_ids << metadata[:source_producto_id] if metadata[:source_producto_id].positive?
      product_ids << metadata[:target_producto_id] if metadata[:target_producto_id].positive?
      user_ids << metadata[:user_id] if metadata[:user_id].positive?
      grouped[metadata[:exchange_token]] << {
        lot: lot,
        metadata: metadata,
      }
    end

    products_map = current_business.productos.where(id: product_ids.uniq).index_by(&:id)
    users_map = User.where(id: user_ids.uniq).index_by(&:id)

    @exchange_history_rows = grouped.map do |token, rows|
      first_row = rows.first
      row_from_source = rows.find do |row|
        row[:metadata][:source_producto_id] == first_row[:metadata][:source_producto_id] &&
          row[:metadata][:target_producto_id] == first_row[:metadata][:target_producto_id]
      end

      source_id = first_row[:metadata][:source_producto_id]
      target_id = first_row[:metadata][:target_producto_id]
      user_id = first_row[:metadata][:user_id]

      {
        token: token,
        occurred_at: rows.map { |row| row[:lot].purchased_at || row[:lot].created_at }.compact.min,
        source_product_name: products_map[source_id]&.display_name_with_presentation || "Producto ##{source_id}",
        target_product_name: products_map[target_id]&.display_name_with_presentation || "Producto ##{target_id}",
        transferred_quantity: row_from_source&.dig(:metadata, :quantity).to_d,
        created_by_name: users_map[user_id]&.display_name.presence || users_map[user_id]&.full_name.presence || "Usuario ##{user_id}",
      }
    end.sort_by { |row| row[:occurred_at] || Time.at(0) }.reverse
  end

  def history
    scope = current_business.loss_recovery_entries.includes(:venta, :account).order(occurred_at: :desc)

    @from = parse_filter_date(params[:from])
    @to = parse_filter_date(params[:to])

    if @from.present?
      scope = scope.where("occurred_at >= ?", @from.in_time_zone.beginning_of_day)
    end

    if @to.present?
      scope = scope.where("occurred_at <= ?", @to.in_time_zone.end_of_day)
    end

    @entries = scope
    @summary = {
      total_excess_usd: @entries.sum(:excess_usd).to_d.round(2),
      total_base_usd: @entries.sum(:charged_total_usd).to_d.round(2),
      count: @entries.count,
    }
  end

  def update_settings
    attrs = params.require(:loss_recovery_setting).permit(:active, :surcharge_percent, :min_invoice_total_usd)

    attrs[:surcharge_percent] = parse_decimal(attrs[:surcharge_percent]) if attrs.key?(:surcharge_percent)
    attrs[:min_invoice_total_usd] = parse_decimal(attrs[:min_invoice_total_usd]) if attrs.key?(:min_invoice_total_usd)

    @setting.assign_attributes(attrs)
    @setting.active = ActiveModel::Type::Boolean.new.cast(attrs[:active])

    if @setting.save
      redirect_to loss_recoveries_path, notice: "Configuracion de recuperacion actualizada."
    else
      @recent_entries = current_business.loss_recovery_entries.includes(:venta, :account).order(occurred_at: :desc).limit(20)
      @summary = loss_recovery_summary
      render :index, status: :unprocessable_entity
    end
  end

  # GET /recuperacion-perdidas/facturar-perdida
  def new_recovery_invoice
    @query_text = params[:query_text].to_s.strip
    scope = recovery_invoice_products_scope(@query_text)
    per_page = normalized_products_per_page
    @products_page = normalized_products_page
    @products_total_count = scope.count
    @products_total_pages = [(@products_total_count.to_f / per_page).ceil, 1].max
    @products_page = @products_total_pages if @products_page > @products_total_pages
    offset = (@products_page - 1) * per_page
    @productos = scope.offset(offset).limit(per_page)

    if request.format.json?
      render json: {
        products: @productos.map { |producto| recovery_invoice_product_payload(producto) },
        meta: {
          page: @products_page,
          per_page: per_page,
          total_pages: @products_total_pages,
          total_count: @products_total_count,
        },
      }
      return
    end
  end

  # POST /recuperacion-perdidas/facturar-perdida
  def create_recovery_invoice
    items_json = params[:items_json].to_s
    if items_json.blank?
      return redirect_to new_recovery_invoice_loss_recoveries_path, alert: 'No se proporcionaron items para la factura.'
    end

    items = JSON.parse(items_json) rescue nil
    return redirect_to new_recovery_invoice_loss_recoveries_path, alert: 'Formato de items inválido.' if items.blank?

    ActiveRecord::Base.transaction do
      invoice = current_business.recovery_invoices.create!(user: Current.user, occurred_at: Time.current)
      total = 0.to_d

      items.each do |it|
        producto = operational_loss_recovery_products_scope.find_by(id: it['producto_id'])
        raise ActiveRecord::RecordNotFound, 'Producto no encontrado' unless producto

        variation_id = it['product_variation_id']
        quantity = parse_decimal(it['quantity']).to_d
        unit_price = parse_decimal(it['unit_price_usd']).to_d
        line_total = (quantity * unit_price).round(2)

        # consume inventory with breakdown so we can restore later
        breakdown = producto.consume_variation_stock_with_breakdown!(variation_id: variation_id, quantity_units: quantity) || []

        invoice.recovery_invoice_items.create!(producto: producto, product_variation_id: variation_id, quantity: quantity, unit_price_usd: unit_price, total_price_usd: line_total, lot_breakdown: breakdown)

        total += line_total
      end

      invoice.update!(total_usd: total)
    end

    redirect_to recovery_invoices_loss_recoveries_path, notice: 'Factura de recuperación registrada correctamente.'
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    redirect_to new_recovery_invoice_loss_recoveries_path, alert: e.message
  end

  # DELETE /recuperacion-perdidas/facturas-perdida/:id
  def destroy_recovery_invoice
    invoice = current_business.recovery_invoices.find_by(id: params[:id])
    if invoice.blank?
      return redirect_to recovery_invoices_loss_recoveries_path, alert: 'Factura no encontrada.'
    end

    ActiveRecord::Base.transaction do
      # Restore inventory based on lot_breakdown saved in items
      invoice.recovery_invoice_items.each do |item|
        breakdown = normalized_recovery_invoice_lot_breakdown_for(item)

        if breakdown.blank?
          restore_recovery_invoice_item_without_breakdown!(item: item, invoice: invoice)
          next
        end

        breakdown.each do |entry|
          lot = StockLot
                .joins(:producto)
                .where(productos: { business_id: current_business.id })
                .find_by(id: entry['stock_lot_id'])
          raise ActiveRecord::RecordNotFound, "Lote #{entry['stock_lot_id']} no encontrado. No se puede restaurar." unless lot

          # find variation row in that lot
          if item.product_variation_id.present?
            row = lot.stock_lot_variations.find_by(product_variation_id: item.product_variation_id)
          else
            row = lot.stock_lot_variations.first
          end

          raise ActiveRecord::RecordNotFound, "No se encuentra la variación en el lote #{lot.id}." unless row

          restored = lot.restore_variation_units!(
            variation_id: item.product_variation_id,
            quantity_units: BigDecimal(entry['quantity'].to_s),
          )
          if restored < BigDecimal(entry['quantity'].to_s)
            raise ActiveRecord::RecordInvalid.new(invoice), "No hay capacidad suficiente para restaurar el lote #{lot.id}."
          end
        end
      end

      invoice.destroy!
    end

    redirect_to recovery_invoices_loss_recoveries_path, notice: 'Factura eliminada y stock restaurado correctamente.'
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    redirect_to recovery_invoices_loss_recoveries_path, alert: e.message
  end

  # GET /recuperacion-perdidas/facturas-perdida
  def recovery_invoices
    scope = current_business
            .recovery_invoices
            .includes(:user, recovery_invoice_items: %i[producto product_variation])
            .order(occurred_at: :desc)
    @recovery_invoices = scope.limit(500)
  end

  def replenishments
    @query_text = params[:query_text].to_s.strip

    scope = operational_loss_recovery_products_scope
                          .includes(:categoria, :product_variations, :stock_lot_variations, foto_attachment: :blob)
                          .order(Arel.sql('LOWER(productos.descripcion) ASC, productos.id ASC'))

    if @query_text.present?
      terms = @query_text.downcase.split(/\s+/).map(&:strip).reject(&:blank?).uniq
      if terms.any?
        where_clauses = terms.map.with_index { |_, idx| "LOWER(productos.descripcion) LIKE :term#{idx}" }
        bind_values = terms.each_with_index.to_h { |term, idx| ["term#{idx}".to_sym, "%#{ActiveRecord::Base.sanitize_sql_like(term)}%"] }
        scope = scope.where(where_clauses.join(' AND '), bind_values)
      end
    end

    @productos = scope.limit(400)
  end

  def create_replenishment
    producto = operational_loss_recovery_products_scope.find_by(id: replenishment_params[:producto_id])
    return redirect_to replenishments_loss_recoveries_path, alert: 'Producto no encontrado.' if producto.blank?

    variation = producto.product_variations.find_by(id: replenishment_params[:product_variation_id])
    if variation.blank?
      return redirect_to replenishments_loss_recoveries_path,
                         alert: 'Debes seleccionar una variacion valida del producto.'
    end

    quantity = parse_decimal(replenishment_params[:quantity]).to_d.round(3)
    unless quantity.positive?
      return redirect_to replenishments_loss_recoveries_path,
                         alert: 'La cantidad debe ser mayor a cero.'
    end

    occurred_on = parse_filter_date(replenishment_params[:occurred_on]) || Time.current.in_time_zone('America/Caracas').to_date
    default_unit_cost_usd = producto.highest_active_lot_unit_cost_usd.to_d
    unit_cost_usd = default_unit_cost_usd.positive? ? default_unit_cost_usd.round(2) : 0.to_d
    lot_description = build_replenishment_lot_description

    ActiveRecord::Base.transaction do
      lot = producto.stock_lots.create!(
        factura_item_id: nil,
        unit_cost_usd: unit_cost_usd,
        quantity_in: quantity,
        quantity_remaining: quantity,
        purchased_at: occurred_on.in_time_zone('America/Caracas').end_of_day,
        supplier_name: 'Reposicion por sobrante',
        description: lot_description
      )

      lot.stock_lot_variations.create!(
        product_variation_id: variation.id,
        variation_description: variation.description.to_s,
        quantity_in: quantity,
        quantity_remaining: quantity
      )
      lot.sync_quantity_remaining_from_variations!
    end
    respond_to do |format|
      format.html do
        redirect_to replenishments_loss_recoveries_path,
                    notice: "Se agregaron #{quantity.to_s('F')} unidad(es) a #{producto.descripcion} (#{variation.description})."
      end
      format.json do
        render json: { success: true, message: "Se agregaron #{quantity.to_s('F')} unidad(es) a #{producto.descripcion} (#{variation.description}).", lot_id: lot.id, producto_id: producto.id, variation_id: variation.id, quantity: quantity.to_s('F') }, status: :ok
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    respond_to do |format|
      format.html do
        redirect_to replenishments_loss_recoveries_path,
                    alert: e.record&.errors&.full_messages&.to_sentence.presence || e.message
      end
      format.json do
        render json: { success: false, error: e.record&.errors&.full_messages&.to_sentence.presence || e.message }, status: :unprocessable_entity
      end
    end
  end

  def replenishment_history
    @from = parse_filter_date(params[:from])
    @to = parse_filter_date(params[:to])

    scope = StockLot
            .joins(:producto)
            .includes(:producto, stock_lot_variations: :product_variation)
            .where(productos: { business_id: current_business.id })
            .where("stock_lots.description LIKE ?", "#{REPLENISHMENT_LOT_PREFIX}%")
            .order(purchased_at: :desc, created_at: :desc)

    if @from.present?
      scope = scope.where("stock_lots.purchased_at >= ?", @from.in_time_zone.beginning_of_day)
    end

    if @to.present?
      scope = scope.where("stock_lots.purchased_at <= ?", @to.in_time_zone.end_of_day)
    end

    @replenishment_lots = scope.limit(500)
    @replenishment_summary = {
      count: scope.count,
      quantity_in: scope.sum(:quantity_in).to_d.round(3),
      quantity_remaining: scope.sum(:quantity_remaining).to_d.round(3),
    }
  end

  def destroy_replenishment
    lot = StockLot
          .joins(:producto)
          .where(productos: { business_id: current_business.id })
          .where("stock_lots.description LIKE ?", "#{REPLENISHMENT_LOT_PREFIX}%")
          .find_by(id: params[:id])

    if lot.blank?
      return redirect_to replenishment_history_loss_recoveries_path(history_redirect_params),
                         alert: 'No se encontro el ingreso de reposicion seleccionado.'
    end

    quantity_in = lot.quantity_in.to_d.round(3)
    quantity_remaining = lot.quantity_remaining.to_d.round(3)

    if quantity_remaining < quantity_in
      return redirect_to replenishment_history_loss_recoveries_path(history_redirect_params),
                         alert: 'No se puede revertir este ingreso porque ya se registro una venta donde se vendio una unidad de ese lote.'
    end

    ActiveRecord::Base.transaction do
      lot.destroy!
    end

    redirect_to replenishment_history_loss_recoveries_path(history_redirect_params),
                notice: 'Ingreso de reposicion eliminado y lote revertido correctamente.'
  rescue ActiveRecord::RecordNotDestroyed => e
    redirect_to replenishment_history_loss_recoveries_path(history_redirect_params),
                alert: e.record&.errors&.full_messages&.to_sentence.presence || 'No se pudo eliminar el ingreso de reposicion.'
  end

  private

  def load_setting
    @setting = current_business.loss_recovery_setting || current_business.build_loss_recovery_setting
  end

  def loss_recovery_summary
    entries = current_business.loss_recovery_entries
    invoices_total = current_business.recovery_invoices.sum(:total_usd).to_d
    total_excess = entries.sum(:excess_usd).to_d - invoices_total
    sales_difference = sales_difference_summary
    {
      total_excess_usd: total_excess.round(2),
      total_base_usd: entries.sum(:charged_total_usd).to_d.round(2),
      count: entries.count,
      undelivered_change_usd: sales_difference[:undelivered_change_usd],
      shortage_discount_usd: sales_difference[:shortage_discount_usd],
      net_sales_difference_usd: sales_difference[:net_sales_difference_usd],
    }
  end

  def sales_difference_summary
    paid_sales_scope = current_business.ventas.where(status: "paid")
    paid_sales = paid_sales_scope.select(:id, :total_usd, :base_currency, :tasa_dolar, :notes)
    return {
      undelivered_change_usd: 0.to_d,
      shortage_discount_usd: 0.to_d,
      net_sales_difference_usd: 0.to_d,
    } unless paid_sales_scope.exists?

    payments_by_sale = current_business
      .venta_payments
      .where(venta_id: paid_sales_scope.select(:id))
      .group(:venta_id, :payment_kind)
      .sum(:amount_usd)

    undelivered_change_usd = 0.to_d
    shortage_discount_usd = 0.to_d

    paid_sales.find_each do |sale|
      notes_payload = parse_json_notes_payload(sale.notes)
      discount_info = checkout_discount_for_summary(sale, notes_payload: notes_payload)
      discount_amount_usd = discount_info[:amount_usd]

      total_due_usd = (sale.total_usd.to_d - discount_amount_usd).round(2)
      total_due_usd = 0.to_d if total_due_usd.negative?

      paid_in_usd = payments_by_sale.fetch([sale.id, "in"], 0).to_d.round(2)
      paid_out_usd = payments_by_sale.fetch([sale.id, "out"], 0).to_d.round(2)

      expected_change_usd = (paid_in_usd - total_due_usd).round(2)
      expected_change_usd = 0.to_d if expected_change_usd.negative?

      missing_change_usd = (expected_change_usd - paid_out_usd).round(2)
      recovery_excess_usd = loss_recovery_excess_for_summary(notes_payload)
      missing_change_usd = (missing_change_usd - recovery_excess_usd).round(2)
      missing_change_usd = 0.to_d if missing_change_usd.negative?
      undelivered_change_usd += missing_change_usd

      if discount_info[:reason] == "exoneracion_de_faltante"
        shortage_discount_usd += discount_amount_usd
      end
    end

    {
      undelivered_change_usd: undelivered_change_usd.round(2),
      shortage_discount_usd: shortage_discount_usd.round(2),
      net_sales_difference_usd: (undelivered_change_usd - shortage_discount_usd).round(2),
    }
  end

  def checkout_discount_for_summary(sale, notes_payload:)
    raw_discount = notes_payload["checkout_discount"]
    return { amount_usd: 0.to_d, reason: nil } unless raw_discount.is_a?(Hash)

    amount = parse_decimal(raw_discount["amount"]).to_d.round(2)
    return { amount_usd: 0.to_d, reason: nil } unless amount.positive?

    currency = raw_discount["currency"].to_s.upcase.presence || sale.base_currency.to_s.upcase
    rate = sale.tasa_dolar.to_d

    amount_usd = case currency
                 when "USD"
                   amount
                 when "VES"
                   rate.positive? ? (amount / rate).round(2) : 0.to_d
                 else
                   amount
                 end

    {
      amount_usd: amount_usd.round(2),
      reason: raw_discount["reason"].to_s.strip,
    }
  end

  def loss_recovery_excess_for_summary(notes_payload)
    raw_loss_recovery = notes_payload["loss_recovery"]
    return 0.to_d unless raw_loss_recovery.is_a?(Hash)
    return 0.to_d unless ActiveModel::Type::Boolean.new.cast(raw_loss_recovery["applied"])

    excess_usd = parse_decimal(raw_loss_recovery["excess_usd"]).to_d.round(2)
    return 0.to_d unless excess_usd.positive?

    excess_usd
  end

  def parse_json_notes_payload(raw_notes)
    JSON.parse(raw_notes.to_s)
  rescue JSON::ParserError
    {}
  end

  def parse_filter_date(value)
    return nil if value.blank?

    normalized = value.to_s.strip
    return nil if normalized.blank?

    Date.strptime(normalized, '%Y-%m-%d')
  rescue ArgumentError
    Date.strptime(normalized, '%d-%m-%Y')
  rescue ArgumentError
    nil
  end

  def parse_decimal(value)
    return 0.to_d if value.nil?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.gsub(/[^\d,.-]/, "")
    if cleaned.include?(",") && cleaned.include?(".")
      cleaned = cleaned.gsub(".", "").tr(",", ".")
    elsif cleaned.include?(",")
      cleaned = cleaned.tr(",", ".")
    end

    BigDecimal(cleaned)
  rescue ArgumentError
    0.to_d
  end

  def replenishment_params
    params.permit(:producto_id, :product_variation_id, :quantity, :occurred_on)
  end

  def stock_exchange_params
    params.permit(:source_producto_id, :target_producto_id, :quantity, :occurred_on)
  end

  def build_replenishment_lot_description
    actor_name = Current.user&.display_name.to_s.strip
    actor_name = Current.user&.full_name.to_s.strip if actor_name.blank?
    actor_name = Current.user&.username.to_s.strip if actor_name.blank?
    actor_name = Current.user&.email.to_s.strip if actor_name.blank?
    actor_suffix = actor_name.present? ? " - #{actor_name}" : ''
    "#{REPLENISHMENT_LOT_PREFIX}#{actor_suffix}"
  end

  def exchange_products_scope
    current_business
      .productos
      .includes(:product_variations, :stock_lot_variations)
      .order(Arel.sql('LOWER(productos.descripcion) ASC, productos.id ASC'))
  end

  def unique_variation_for_stock_exchange!(producto, role_name:)
    variations = producto.product_variations.order(:id).to_a
    return variations.first if variations.size == 1

    raise ActiveRecord::RecordInvalid.new(producto),
          "El producto #{role_name} (#{producto.descripcion}) debe tener una sola variacion para intercambiar existencias."
  end

  def build_stock_exchange_lot_description(exchange_token:, source_producto:, target_producto:, quantity:)
    actor_id = Current.user&.id.to_i
    actor_name = Current.user&.display_name.presence || Current.user&.full_name.presence || Current.user&.username.presence || Current.user&.email.presence || "Usuario #{actor_id}"
    normalized_quantity = quantity.to_d.round(3).to_s('F')
    "#{STOCK_EXCHANGE_LOT_PREFIX} [EX:#{exchange_token}] [FROM:#{source_producto.id}] [TO:#{target_producto.id}] [QTY:#{normalized_quantity}] [USER:#{actor_id}] - #{actor_name}"
  end

  def create_stock_exchange_lot!(producto:, variation:, quantity:, unit_cost_usd:, occurred_on:, description:)
    return if quantity.to_d <= 0

    StockLot.transaction do
      lot = producto.stock_lots.create!(
        factura_item_id: nil,
        unit_cost_usd: unit_cost_usd.to_d.round(4),
        quantity_in: quantity.to_d,
        quantity_remaining: quantity.to_d,
        purchased_at: occurred_on.in_time_zone('America/Caracas').end_of_day,
        supplier_name: 'Intercambio de existencias',
        description: description
      )

      lot.stock_lot_variations.create!(
        product_variation_id: variation.id,
        variation_description: variation.description.to_s,
        quantity_in: quantity.to_d,
        quantity_remaining: quantity.to_d
      )
      lot.sync_quantity_remaining_from_variations!
    end
  end

  def average_cost_for_stock_exchange(breakdown)
    rows = Array(breakdown)
    return 0.to_d if rows.empty?

    total_quantity = rows.sum { |row| parse_decimal(row[:quantity] || row['quantity']).to_d }
    return 0.to_d if total_quantity <= 0

    total_cost = rows.sum do |row|
      quantity = parse_decimal(row[:quantity] || row['quantity']).to_d
      unit_cost = parse_decimal(row[:unit_cost_usd] || row['unit_cost_usd']).to_d
      quantity * unit_cost
    end

    (total_cost / total_quantity).round(4)
  end

  def stock_exchange_lots_scope
    StockLot
      .joins(:producto)
      .includes(:producto)
      .where(productos: { business_id: current_business.id })
      .where("stock_lots.description LIKE ?", "#{STOCK_EXCHANGE_LOT_PREFIX}%")
  end

  def stock_exchange_metadata_for(description)
    return nil if description.blank?

    exchange_token = description[/\[EX:([^\]]+)\]/, 1].to_s.strip
    source_id = description[/\[FROM:(\d+)\]/, 1].to_i
    target_id = description[/\[TO:(\d+)\]/, 1].to_i
    quantity = parse_decimal(description[/\[QTY:([^\]]+)\]/, 1]).to_d
    user_id = description[/\[USER:(\d+)\]/, 1].to_i

    return nil if exchange_token.blank? || source_id <= 0 || target_id <= 0

    {
      exchange_token: exchange_token,
      source_producto_id: source_id,
      target_producto_id: target_id,
      quantity: quantity,
      user_id: user_id,
    }
  end

  def render_stock_exchange_error(message)
    respond_to do |format|
      format.html { redirect_to loss_recoveries_path, alert: message }
      format.json { render json: { success: false, error: message }, status: :unprocessable_entity }
    end
  end

  def history_redirect_params
    params.permit(:from, :to).to_h
  end

  def recovery_invoice_products_scope(query_text)
    scope = operational_loss_recovery_products_scope.includes(:product_variations, :stock_lot_variations, foto_attachment: :blob)
                          .order(Arel.sql('LOWER(productos.descripcion) ASC, productos.id ASC'))

    normalized_query = query_text.to_s.strip
    return scope if normalized_query.blank?

    terms = normalized_query.downcase.split(/\s+/).map(&:strip).reject(&:blank?).uniq
    return scope if terms.blank?

    where_clauses = terms.map.with_index { |_, idx| "LOWER(productos.descripcion) LIKE :term#{idx}" }
    bind_values = terms.each_with_index.to_h do |term, idx|
      ["term#{idx}".to_sym, "%#{ActiveRecord::Base.sanitize_sql_like(term)}%"]
    end
    scope.where(where_clauses.join(' AND '), bind_values)
  end

  def normalized_products_page
    page = params[:page].to_i
    page.positive? ? page : 1
  end

  def normalized_products_per_page
    requested = params[:per_page].to_i
    return RECOVERY_INVOICE_PRODUCTS_PER_PAGE if requested <= 0

    [requested, 100].min
  end

  def recovery_invoice_product_payload(producto)
    variations = producto.product_variations.sort_by(&:id).map do |variation|
      raw_price = (variation.try(:precio_venta_usd) || producto.precio_venta_usd).to_d
      available_qty = producto.stock_lot_variations
                             .select { |row| row.product_variation_id == variation.id }
                             .sum { |row| row.quantity_remaining.to_d }

      {
        id: variation.id,
        name: variation.description.to_s,
          available: available_qty.to_d.to_s('F'),
        price_value: raw_price.to_s('F'),
        price_label: helpers.number_with_precision(raw_price, precision: 2, delimiter: '.', separator: ','),
      }
    end

    {
      id: producto.id,
      name: producto.display_name_with_presentation,
      variations_label: producto.product_variations.sort_by(&:id).map { |v| v.description.to_s }.join(', '),
      total_quantity: producto.total_quantity.to_d.to_s('F'),
      variations: variations,
    }
  end

  def normalized_recovery_invoice_lot_breakdown_for(item)
    raw_rows = item.lot_breakdown
    parsed_rows = if raw_rows.is_a?(String)
                    JSON.parse(raw_rows) rescue []
                  else
                    Array(raw_rows)
                  end

    rows = parsed_rows.filter_map do |row|
      source = row.respond_to?(:to_h) ? row.to_h : {}
      stock_lot_id = source['stock_lot_id'] || source[:stock_lot_id]
      quantity = parse_decimal(source['quantity'] || source[:quantity]).to_d

      next if stock_lot_id.blank? || !quantity.positive?

      {
        'stock_lot_id' => stock_lot_id.to_i,
        'quantity' => quantity,
      }
    end

    rows
  end

  def restore_recovery_invoice_item_without_breakdown!(item:, invoice:)
    raise ActiveRecord::RecordInvalid.new(item),
          "No se puede eliminar la factura de recuperacion ##{invoice.id}: el item ##{item.id} no tiene desglose de lotes verificable."
  end

  def operational_loss_recovery_products_scope
    scope = current_business.productos
    scope = scope.where(retired_at: nil) if Producto.column_names.include?('retired_at')
    scope
  end
end
