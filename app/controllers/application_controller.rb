class ApplicationController < ActionController::Base
  include Authentication
  include Authorization
  include Pagy::Backend

  rescue_from ActionController::InvalidAuthenticityToken, with: :handle_invalid_authenticity_token

  before_action :set_tasas
  before_action :set_business_context
  before_action :set_active_cashier_context
  before_action :set_header_notifications
  before_action :set_header_recarga_summary
  around_action :with_currency_converter_rate_cache

  private

  def with_currency_converter_rate_cache
    CurrencyConverter.with_request_rate_cache { yield }
  end

  def handle_invalid_authenticity_token
    respond_to do |format|
      format.json { render json: { error: 'Tu sesion expiro. Recarga la pagina e intenta nuevamente.' }, status: :unprocessable_entity }
      format.html { redirect_to login_path, alert: 'Tu sesion expiro. Inicia sesion nuevamente.' }
      format.any { head :unprocessable_entity }
    end
  end

  def set_tasas
    return unless request.format.html? || request.format.turbo_stream?

    customer_mode = Current.user&.customer_mode?(Current.business)
    cache_key = [
      "latest-tasas-v1",
      current_business&.id || "global",
      customer_mode ? "customer" : "staff"
    ]

    cached_rates = Rails.cache.fetch(cache_key, expires_in: 90.seconds) do
      rates = TasaCambio.latest_distinct_by_description.to_a
      if customer_mode
        rates.select! { |rate| %w[Dolar\ BCV Euro\ BCV].include?(rate.description.to_s) }
      end

      rates.map do |rate|
        {
          description: rate.description.to_s,
          valor: rate.valor.to_d,
          symbol: rate.symbol.to_s,
        }
      end
    end

    @latest_tasas = cached_rates
    tasas_by_description = cached_rates.index_by { |rate| rate[:description] }

    dolar_bcv = tasas_by_description["Dolar BCV"]
    euro_bcv = tasas_by_description["Euro BCV"]
    unidad_vi = tasas_by_description["Unidad VI"]

    @tasa_dolar_bcv = dolar_bcv&.dig(:valor) || "No disponible"
    @tasa_euro_bcv = euro_bcv&.dig(:valor) || "No disponible"
    @unidad_VI = unidad_vi&.dig(:valor) || "No disponible"
    @tasa_dolar_bcv_symbol = dolar_bcv&.dig(:symbol).presence || "$"
    @tasa_euro_bcv_symbol = euro_bcv&.dig(:symbol).presence || "€"
    @unidad_VI_symbol = unidad_vi&.dig(:symbol).presence || "Bs"
    @tasas = tasas_by_description.transform_values { |rate| rate[:valor] }
  end

  def set_business_context
    return unless ActiveRecord::Base.connection.data_source_exists?('businesses')

    scoped_businesses = if Current.user&.admin?
                          Business.order(:name)
                        elsif Current.user.present?
                          assignment_ids = Current.user.business_user_assignments.active.select(:business_id)
                          if Current.user.business_user_assignments.active.exists?
                            Business.where(id: assignment_ids).order(:name)
                          elsif Current.user.business_id.present?
                            Business.where(id: Current.user.business_id).order(:name)
                          else
                            Business.none
                          end
                        else
                          Business.order(:name)
                        end

    @businesses = scoped_businesses.to_a

    @current_business = if session[:business_id].present?
                          @businesses.find { |business| business.id == session[:business_id].to_i }
                        end
    @current_business ||= @businesses.first

    if Current.user.present? && !Current.user.admin?
      unless Current.user.assigned_to_business?(@current_business)
        @current_business = @businesses.find { |business| Current.user.assigned_to_business?(business) } || @current_business
      end
    end

    session[:business_id] = @current_business&.id
    return unless Current.is_a?(Class) && Current.respond_to?(:business=)

    Current.business = @current_business
  end

  def set_header_notifications
    @header_notifications = []
    @header_notifications_count = 0
    return unless request.format.html? || request.format.turbo_stream?
    return unless Current.user.present?
    return if current_business.blank?

    @header_notifications = cached_header_notifications

    active_kinds = @header_notifications.map { |notification| notification[:kind].to_s }
    dismissed_kinds = dismissed_header_notification_kinds & active_kinds
    persist_dismissed_header_notification_kinds(dismissed_kinds)

    @header_notifications.reject! do |notification|
      dismissed_kinds.include?(notification[:kind].to_s)
    end

    @header_notifications_count = @header_notifications.size
  end

  def cached_header_notifications
    user = Current.user
    cache_key = [
      "header-notifications-v1",
      current_business.id,
      user.admin? ? "admin" : (user.manager?(current_business) ? "manager" : "staff")
    ]

    Rails.cache.fetch(cache_key, expires_in: 90.seconds) do
      build_header_notifications_for(user)
    end
  end

  def build_header_notifications_for(user)
    notifications = []
    can_view_admin_only_notifications = user.admin?
    can_view_low_stock_notification = user.admin? || user.manager?(current_business) || user.standard_staff?(current_business)

    if can_view_admin_only_notifications
      pending_pos_settlements_count = current_business
                                      .accounts
                                      .where(account_type: "pos")
                                      .joins(:account_settlements)
                                      .where(account_settlements: { processed_at: nil })
                                      .count

      if pending_pos_settlements_count.positive?
        notifications << {
          kind: "pos_settlements",
          title: "Cierres POS pendientes",
          summary: "Hay #{pending_pos_settlements_count} cierres de punto de venta pendientes por procesar.",
          href: accounts_path,
          count: pending_pos_settlements_count,
        }
      end

      pending_biopago_account_ids = AccountMovement
                                    .joins(:account)
                                    .where(accounts: { business_id: current_business.id, account_type: "biopago" })
                                    .where(account_settlement_id: nil)
                                    .where("occurred_at < ?", closure_reference_day_start_caracas)
                                    .distinct
                                    .pluck(:account_id)

      if pending_biopago_account_ids.any?
        notifications << {
          kind: "biopago_closures",
          title: "Cierres Biopago pendientes",
          summary: "Hay #{pending_biopago_account_ids.size} cuentas Biopago con cierre diario pendiente.",
          href: account_path(pending_biopago_account_ids.first),
          count: pending_biopago_account_ids.size,
        }
      end
    end

    if can_view_low_stock_notification
      low_stock_product_ids = ProductVariation
                              .joins(:producto)
                              .where(productos: { business_id: current_business.id })
                              .where("COALESCE(product_variations.safety_stock, 0) > 0")
                              .left_joins(:stock_lot_variations)
                              .group("product_variations.id", "product_variations.producto_id", "product_variations.safety_stock")
                              .having("COALESCE(SUM(stock_lot_variations.quantity_remaining), 0) <= COALESCE(product_variations.safety_stock, 0)")
                              .pluck(Arel.sql("DISTINCT product_variations.producto_id"))

      if low_stock_product_ids.any?
        notifications << {
          kind: "low_stock",
          title: "Stock bajo",
          summary: "Hay productos con stock bajo.",
          href: productos_path(low_stock: 1),
          count: low_stock_product_ids.size,
        }
      end
    end

    if can_view_admin_only_notifications
      below_target_margin_count = Rails.cache.fetch(["below-target-margin-v1", current_business.id], expires_in: 5.minutes) do
        productos_scope = current_business.productos.includes(:stock_lots)
        if Producto.reflect_on_association(:profit_margin_preset).present?
          productos_scope = productos_scope.includes(:profit_margin_preset)
        end

        productos_scope.count(&:below_target_margin_for_highest_active_lot?)
      end

      if below_target_margin_count.positive?
        notifications << {
          kind: "below_target_margin",
          title: "Precio bajo objetivo",
          summary: "Hay productos con precio por debajo del porcentaje fijado para el producto.",
          href: productos_path(below_target_margin: 1),
          count: below_target_margin_count,
        }
      end
    end

    notifications
  end

  def set_active_cashier_context
    @header_open_cash_shift = nil
    @header_active_cashier = nil
    return unless request.format.html? || request.format.turbo_stream?
    return if current_business.blank?

    @header_open_cash_shift = current_business.cash_shifts.open.includes(:active_cashier).first
    @header_active_cashier = @header_open_cash_shift&.active_cashier
  end

  def set_header_recarga_summary
    @header_recarga_summary = []
    return unless request.format.html? || request.format.turbo_stream?
    return if current_business.blank?

    services = current_business
               .services
               .joins(:system_service)
               .where('LOWER(system_services.name) LIKE ?', '%recarga%')
               .select('services.description', 'services.recarga_min_amount', 'system_services.name AS system_name')
               .order('system_services.name ASC, services.description ASC')

    @header_recarga_summary = services.map do |service|
      {
        service_name: service.description,
        system_name: service.read_attribute(:system_name),
        min_amount: service.recarga_min_amount
      }
    end
  end

  def dismissed_header_notification_kinds
    dismiss_scope_key = header_notification_dismiss_scope_key
    return [] if dismiss_scope_key.blank?

    dismissed_store = session[:dismissed_header_notifications]
    return [] unless dismissed_store.is_a?(Hash)

    raw = dismissed_store[dismiss_scope_key] || dismissed_store[dismiss_scope_key.to_sym]
    Array(raw).map(&:to_s)
  end

  def persist_dismissed_header_notification_kinds(kinds)
    dismiss_scope_key = header_notification_dismiss_scope_key
    return if dismiss_scope_key.blank?

    session[:dismissed_header_notifications] ||= {}
    session[:dismissed_header_notifications][dismiss_scope_key] = Array(kinds).map(&:to_s).uniq
  end

  def header_notification_dismiss_scope_key
    user_id = Current.user&.id
    business_id = current_business&.id
    return nil if user_id.blank? || business_id.blank?

    "#{user_id}:#{business_id}"
  end

  attr_reader :current_business

  def current_user
    Current.user
  end

  def default_authenticated_path(user = Current.user, business = Current.business)
    return new_session_path if user.blank?

    effective_business = business.presence || Current.business.presence
    if effective_business.blank? && !user.admin?
      effective_business = user.business_user_assignments.active.order(:business_id).limit(1).pick(:business_id) ||
                           user.business_id
    end

    return catalogo_productos_path if user.catalog_viewer_mode?(effective_business)

    ventas_path
  end

  def catalogo_public_access?
    return false unless request.path == catalogo_productos_path

    provided_key = params[:access_key].to_s
    expected_key = ENV.fetch('CATALOGO_PUBLIC_KEY', '').to_s
    return false if provided_key.blank? || expected_key.blank?

    ActiveSupport::SecurityUtils.secure_compare(provided_key, expected_key)
  end

  def closure_reference_day_start_caracas
    closure_reference_today_caracas.in_time_zone('America/Caracas').beginning_of_day
  end

  def closure_reference_today_caracas
    base_today = Time.current.in_time_zone('America/Caracas').to_date
    # Ajuste temporal solo para pruebas locales de cierres. Se retirara luego.
    return base_today + 1.day if Rails.env.development? && ENV.fetch('DEV_CLOSURE_TEST_NEXT_DAY', '1') == '1'

    base_today
  end

  def require_business
    return if current_business.present?

    redirect_to new_business_path, alert: 'Crea un negocio para continuar.'
  end
  helper_method :current_business, :current_user, :default_authenticated_path
end
