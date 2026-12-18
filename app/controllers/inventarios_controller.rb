class InventariosController < ApplicationController
  INVENTORY_ITEMS_PER_PAGE = 24

  before_action :require_business
  before_action :require_admin
  before_action :set_active_audit, only: %i[current_audit audit_item mark_all_pending_exact remove_audit_item finalize_audit]

  def index
    products_scope = filtered_inventory_products_scope(query: nil, category_name: nil)

    @inventory_catalog_count = inventory_product_ids_scope.count
    @products_total_count = products_scope.count
    @productos = paginate_scope(products_scope, page: 1, items: INVENTORY_ITEMS_PER_PAGE)
    @products_next_page = next_page_for(total_count: @products_total_count, page: 1, items: INVENTORY_ITEMS_PER_PAGE)

    @product_categories = inventory_products_scope
                .except(:includes, :order)
                          .joins(:categoria)
                          .group('categorias.nombre')
                          .count
                          .sort_by { |nombre, _cantidad| nombre.to_s.downcase }

    @products_payload = build_products_payload(@productos)
    @active_audit = active_audit_for_business
    @audited_items_payload = build_audit_items_payload(@active_audit)
  end

  def finalizadas
    @audits = current_business
      .inventory_audits
      .finished
      .includes(:user, inventory_audit_items: :producto)
      .order(finished_at: :desc, id: :desc)
      .limit(150)
  end

  def finalizada_detalle
    @audit = current_business
      .inventory_audits
      .finished
      .includes(:user, inventory_audit_items: :producto)
      .find_by(id: params[:audit_id].to_i)

    return redirect_to finalizadas_inventarios_path, alert: 'Auditoria finalizada no encontrada.' if @audit.blank?

    @audit_items = @audit.inventory_audit_items
      .includes(:producto)
      .joins(:producto)
      .order('productos.descripcion ASC')
      .to_a
    @faltantes_items = @audit_items.select(&:faltante?)
    @sobrantes_items = @audit_items.select(&:sobrante?)
    @exactos_count = @audit_items.count(&:exacto?)
  end

  def catalog_products
    page = params[:page].to_i
    page = 1 if page < 1

    scope = filtered_inventory_products_scope(
      query: params[:q],
      category_name: params[:category],
    )

    total_count = scope.count
    productos = paginate_scope(scope, page: page, items: INVENTORY_ITEMS_PER_PAGE)

    render json: {
      products: build_products_payload(productos),
      total_count: total_count,
      catalog_count: inventory_product_ids_scope.count,
      next_page: next_page_for(total_count: total_count, page: page, items: INVENTORY_ITEMS_PER_PAGE),
    }
  end

  def products_snapshot
    ids = params[:ids].to_s.split(',').filter_map do |value|
      integer_id = value.to_i
      integer_id.positive? ? integer_id : nil
    end.uniq

    scope = inventory_products_scope
    scope = scope.where(id: ids) if ids.any?

    render json: {
      products: build_products_payload(scope),
    }
  end

  def start_audit
    audit = active_audit_for_business

    if audit.blank?
      audit = current_business.inventory_audits.create!(
        user: Current.user,
        status: :in_progress,
        started_at: Time.current,
      )
    end

    render json: {
      audit: serialize_audit(audit),
      items: build_audit_items_payload(audit),
    }
  end

  def current_audit
    render json: {
      audit: serialize_audit(@active_audit),
      items: build_audit_items_payload(@active_audit),
    }
  end

  def audit_item
    return render_no_active_audit if @active_audit.blank?

    product_id = params[:producto_id].to_i
    producto = inventory_products_scope.find_by(id: product_id)
    return render json: { error: 'Producto no encontrado.' }, status: :not_found if producto.blank?

    status = normalize_audit_status(params[:status])
    return render json: { error: 'Estatus de auditoria invalido.' }, status: :unprocessable_entity if status.blank?

    quantity_difference = parse_decimal(params[:quantity_difference], default: 0).abs.round(2)
    quantity_difference = 0.to_d if status == 'exacto'

    if %w[faltante sobrante].include?(status) && !quantity_difference.positive?
      return render json: { error: 'Debes indicar la cantidad del faltante o sobrante.' }, status: :unprocessable_entity
    end

    stock_snapshot = parse_decimal(params[:stock_sistema_momento], default: producto.total_quantity).round(4)

    audit_item = @active_audit.inventory_audit_items.find_or_initialize_by(producto_id: producto.id)
    audit_item.assign_attributes(
      status: status,
      quantity_difference: quantity_difference,
      stock_sistema_momento: stock_snapshot,
      audited_at: Time.current,
    )
    audit_item.save!

    render json: {
      item: serialize_audit_item(audit_item),
      audit: serialize_audit(@active_audit.reload),
    }
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  rescue StandardError => e
    Rails.logger.error("[Inventario] Error audit_item: #{e.class} - #{e.message}")
    render json: { error: 'Ocurrio un error al guardar la auditoria.' }, status: :internal_server_error
  end

  def mark_all_pending_exact
    return render_no_active_audit if @active_audit.blank?

    pending_ids = inventory_product_ids_scope
      .where.not(id: @active_audit.inventory_audit_items.select(:producto_id))
      .pluck(:id)

    if pending_ids.empty?
      return render json: {
        success: true,
        audited_now: 0,
        audit: serialize_audit(@active_audit.reload),
        items: build_audit_items_payload(@active_audit.reload),
      }
    end

    products = inventory_products_scope.where(id: pending_ids)

    InventoryAuditItem.transaction do
      products.find_each do |producto|
        @active_audit.inventory_audit_items.create!(
          producto_id: producto.id,
          status: :exacto,
          quantity_difference: 0,
          stock_sistema_momento: producto.total_quantity.to_d.round(4),
          audited_at: Time.current,
        )
      end
    end

    render json: {
      success: true,
      audited_now: pending_ids.size,
      audit: serialize_audit(@active_audit.reload),
      items: build_audit_items_payload(@active_audit.reload),
    }
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  rescue StandardError => e
    Rails.logger.error("[Inventario] Error mark_all_pending_exact: #{e.class} - #{e.message}")
    render json: { error: 'No se pudieron marcar los productos pendientes como exactos.' }, status: :internal_server_error
  end

  def remove_audit_item
    return render_no_active_audit if @active_audit.blank?

    product_id = params[:producto_id].to_i
    item = @active_audit.inventory_audit_items.find_by(producto_id: product_id)

    item&.destroy!

    render json: {
      removed_product_id: product_id,
      audit: serialize_audit(@active_audit.reload),
    }
  end

  def finalize_audit
    return render_no_active_audit if @active_audit.blank?

    active_product_ids = inventory_product_ids_scope.pluck(:id)
    audited_product_ids = @active_audit.inventory_audit_items.where(producto_id: active_product_ids).distinct.pluck(:producto_id)
    missing_ids = active_product_ids - audited_product_ids

    if missing_ids.any?
      sample_names = current_business.productos.where(id: missing_ids.first(8)).order(:descripcion).pluck(:descripcion)

      return render json: {
        error: 'No puedes finalizar: falta auditar productos activos.',
        missing_count: missing_ids.size,
        missing_products: sample_names,
      }, status: :unprocessable_entity
    end

    @active_audit.update!(status: :finished, finished_at: Time.current)

    render json: {
      success: true,
      audit: serialize_audit(@active_audit),
    }
  end

  private

  def active_audit_for_business
    current_business.inventory_audits.in_progress.order(started_at: :desc, id: :desc).first
  end

  def set_active_audit
    @active_audit = active_audit_for_business
  end

  def inventory_products_scope
      scope = inventory_product_ids_scope
        .with_attached_foto
        .includes(:categoria, :product_variations, :stock_lot_variations, :stock_lots)
        .order(:descripcion, :id)

      scope
    end

    def inventory_product_ids_scope
      scope = current_business
        .productos

      scope = scope.where(retired_at: nil) if Producto.column_names.include?('retired_at')
    scope = scope.where(available: true) if Producto.column_names.include?('available')
    scope = scope.where(show_in_catalog: true) if Producto.column_names.include?('show_in_catalog')

    scope
  end

  def filtered_inventory_products_scope(query:, category_name:)
    scope = inventory_products_scope

    category_value = category_name.to_s.strip
    if category_value.present?
      scope = scope.joins(:categoria).where('LOWER(categorias.nombre) = ?', category_value.downcase)
    end

    query_value = query.to_s.strip
    return scope if query_value.blank?

    sanitized_query = ActiveRecord::Base.sanitize_sql_like(query_value)
    pattern = "%#{sanitized_query}%"

    scope
      .left_joins(:product_variations, :categoria)
      .where(
        "productos.descripcion ILIKE :query OR COALESCE(product_variations.description, '') ILIKE :query OR COALESCE(categorias.nombre, '') ILIKE :query",
        query: pattern,
      )
      .distinct
  end

  def build_products_payload(productos)
    productos.map do |producto|
      variation_rows = producto.stock_lot_variations.to_a
      variation_groups = variation_rows.group_by(&:product_variation_id)
      variation_totals = variation_groups.transform_values { |rows| rows.sum { |row| row.quantity_remaining.to_d } }

      if producto.product_variations.size == 1
        unique_variation_id = producto.product_variations.first.id
        nil_variation_total = variation_totals[nil].to_d

        if nil_variation_total.positive?
          variation_totals[unique_variation_id] = variation_totals[unique_variation_id].to_d + nil_variation_total
          variation_totals.delete(nil)
        end
      end

      total_units = variation_totals.values.sum
      total_units = producto.stock_lots.to_a.sum { |lot| lot.quantity_remaining.to_d } if total_units.zero?

      variations_payload = producto.product_variations.sort_by(&:id).map do |variation|
        available = variation_totals[variation.id].to_d
        available = total_units if available.zero? && variation_totals.empty? && producto.product_variations.size == 1

        {
          id: variation.id,
          name: variation.description.to_s,
          available: available.to_f,
        }
      end

      {
        id: producto.id,
        name: producto.descripcion.to_s,
        display_name: producto.display_name_with_presentation.to_s,
        category_name: producto.categoria&.nombre.to_s,
        presentation: producto.presentation.to_s,
        presentation_suffix: producto.presentation_display_suffix.to_s,
        available_total: total_units.to_f,
        image_url: (url_for(producto.foto) if producto.foto.attached?),
        variations: variations_payload,
      }
    end
  end

  def build_audit_items_payload(audit)
    return [] if audit.blank?

    audit.inventory_audit_items.includes(:producto).order('productos.descripcion ASC').references(:producto).map do |item|
      serialize_audit_item(item)
    end
  end

  def serialize_audit(audit)
    return nil if audit.blank?

    total_count = inventory_product_ids_scope.count
    audited_count = audit.inventory_audit_items.where(producto_id: inventory_product_ids_scope.select(:id)).distinct.count(:producto_id)
    percent = total_count.positive? ? ((audited_count.to_d / total_count) * 100).round(2).to_f : 0.0

    {
      id: audit.id,
      status: audit.status,
      started_at: audit.started_at,
      finished_at: audit.finished_at,
      audited_count: audited_count,
      total_count: total_count,
      progress_percent: percent,
    }
  end

  def serialize_audit_item(item)
    display_name = item.producto&.display_name_with_presentation.to_s
    fallback_name = item.producto&.descripcion.to_s

    {
      id: item.id,
      producto_id: item.producto_id,
      product_name: display_name.presence || fallback_name,
      status: item.status,
      quantity_difference: item.quantity_difference.to_d.to_f,
      stock_sistema_momento: item.stock_sistema_momento.to_d.to_f,
      audited_at: item.audited_at,
    }
  end

  def normalize_audit_status(value)
    normalized = value.to_s.strip.downcase
    return normalized if InventoryAuditItem.statuses.key?(normalized)

    nil
  end

  def paginate_scope(scope, page:, items:)
    offset = [page - 1, 0].max * items
    scope.offset(offset).limit(items)
  end

  def next_page_for(total_count:, page:, items:)
    page * items < total_count ? page + 1 : nil
  end

  def parse_decimal(value, default: 0)
    return default.to_d if value.nil?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.tr(',', '.')
    BigDecimal(cleaned)
  rescue ArgumentError
    default.to_d
  end

  def render_no_active_audit
    render json: { error: 'No hay una sesion de auditoria activa.' }, status: :unprocessable_entity
  end
end
