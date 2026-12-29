class DebtsController < ApplicationController
  TRANSFER_SOURCE_CLIENT_SENTINEL = '__transfer_source_cliente__'.freeze
  GROUP_ROWS_PAGE_SIZE = 40
  GROUP_PAYMENTS_PAGE_SIZE = 40

  before_action :require_business
  before_action -> { require_module_access!(:deudas) }
  helper_method :oldest_overdue_due_on_for_group, :overdue_count_for_group, :overdue_badges_for_group
  before_action :ensure_can_create_debt!, only: %i[new create prepare_group create_cashea_user_financing]
  before_action :ensure_can_edit_debt!, only: %i[edit update]
  before_action :ensure_can_destroy_debt!, only: %i[destroy hide_paid_group]
  before_action :ensure_can_transfer_debt!, only: %i[transfer_group transfer_destination_clients]
  before_action :set_debt, only: %i[show edit update destroy transfer_group cashea_week_rows group_rows]
  before_action :load_parties, only: %i[new create edit update]
  before_action :load_accounts, only: %i[new create edit update]
  before_action :load_currency_rates, only: %i[new create edit update]

  def index
    @search_query = params[:q].to_s.strip
    @customer_debt_view = current_user_customer_mode?
    @cashea_financing_payable_only = cashea_financing_payable_only_filter?

    scope = debts_index_scope
    scope_debts = sort_debts(scope.to_a)
    pending_debts = sort_debts(debt_balance_scope(scope, paid: false).to_a)
    all_receivable_debts = pending_debts.select(&:receivable?)
    all_payable_debts = pending_debts.select(&:payable?)
    pending_individual_debts = pending_debts
    pending_receivable_individual_debts = pending_individual_debts.select(&:receivable?)
    pending_payable_individual_debts = pending_individual_debts.select(&:payable?)

    all_collapsed_debts = collapse_grouped_debts(scope_debts)
    @collapsed_group_keys = all_collapsed_debts.each_with_object({}) do |debt, hash|
      hash[debt.id] = collapsed_group_key(debt)
    end
    hidden_paid_group_keys = current_business.hidden_debt_groups.pluck(:group_key)

    @debts = all_collapsed_debts.select { |debt| debt_pending_for_index?(debt) }
    @receivable_debts = @debts.select(&:receivable?)
    @payable_debts = @debts.select(&:payable?)
    @receivable_groups = build_cliente_groups(@receivable_debts, sort: :active_overdue_then_alpha)
    @payable_groups = build_payable_groups(@payable_debts, sort: :active_overdue_then_alpha)
    @receivable_group_totals = build_group_totals(@receivable_groups)
    @payable_group_totals = build_group_totals(@payable_groups)

    @receivable_count = count_debt_groups(@receivable_groups)
    @payable_count = count_debt_groups(@payable_groups)
    @receivable_paid_count = paid_debt_count(scope, debt_kind: 'receivable')
    @payable_paid_count = paid_debt_count(scope, debt_kind: 'payable')
    receivable_overdue_debts = all_receivable_debts.select(&:overdue?)
    payable_overdue_debts = all_payable_debts.select(&:overdue?)
    @receivable_overdue_count = receivable_overdue_debts.size
    @payable_overdue_count = payable_overdue_debts.size
    @receivable_overdue_total_usd_bcv = total_usd_balance(receivable_overdue_debts)
    @payable_overdue_total_usd_bcv = total_usd_balance(payable_overdue_debts)
    @receivable_total_usd_bcv = total_usd_balance(all_receivable_debts)
    @payable_total_usd_bcv = total_usd_balance(all_payable_debts)
    @overdue_count = receivable_overdue_debts.size + payable_overdue_debts.size
    @receivable_next_due_on = closest_due_on(pending_receivable_individual_debts)
    @payable_next_due_on = closest_due_on(pending_payable_individual_debts)
    @next_due_on = closest_due_on(pending_individual_debts)
    @search_pending_count = @debts.count
    @search_paid_count = @receivable_paid_count + @payable_paid_count
    @has_any_debts = all_collapsed_debts.any? || @receivable_paid_count.positive? || @payable_paid_count.positive?
    @group_setup_clientes = @customer_debt_view ? [] : current_business.clientes.order(:name)
    @group_setup_currency_options = allowed_group_currency_codes
    @cashea_banner_url = cashea_banner_url_for_admin
  end

  def paid_debts
    section = params[:section].to_s
    debt_kind = section == 'payable' ? 'payable' : 'receivable'

    scope = debts_index_scope.where(debt_kind: debt_kind)
    paid_debts = sort_debts(debt_balance_scope(scope, paid: true).to_a)
    collapsed_paid_debts = collapse_grouped_debts(paid_debts)
    collapsed_group_keys = collapsed_paid_debts.each_with_object({}) do |debt, hash|
      hash[debt.id] = collapsed_group_key(debt)
    end
    hidden_paid_group_keys = current_business.hidden_debt_groups.pluck(:group_key)
    visible_paid_debts = collapsed_paid_debts.reject do |debt|
      hidden_paid_group_keys.include?(collapsed_group_keys[debt.id])
    end

    groups = if debt_kind == 'receivable'
               build_cliente_groups(visible_paid_debts, sort: :paid_recent_desc)
             else
               build_payable_groups(visible_paid_debts, sort: :default)
             end

    render json: {
      html: render_to_string(
        partial: 'debts/paid_groups',
        formats: [:html],
        locals: {
          groups: groups,
          section: section,
          collapsed_group_keys: collapsed_group_keys,
        },
      ),
    }
  end

  def hide_paid_group
    group_key = params[:group_key].to_s.strip

    if group_key.blank?
      redirect_to debts_path, alert: 'No se pudo ocultar el conjunto pagado seleccionado.'
      return
    end

    current_business.hidden_debt_groups.find_or_create_by!(group_key: group_key)
    redirect_to debts_path, notice: 'Conjunto pagado ocultado del listado.'
  rescue ActiveRecord::RecordInvalid
    redirect_to debts_path, alert: 'No se pudo ocultar el conjunto pagado seleccionado.'
  end

  def prepare_group
    debt_kind = params[:debt_kind].to_s

    if debt_kind == 'payable'
      redirect_to new_debt_path(debt_kind: 'payable')
      return
    end

    cliente_id = params[:cliente_id].presence
    currency = params[:currency].to_s.upcase.presence || 'USD'

    if cliente_id.blank?
      redirect_to debts_path, notice: 'Debes seleccionar un cliente para crear o abrir un grupo de deudas.'
      return
    end

    if blocked_group_currency?(currency)
      redirect_to debts_path, notice: 'La moneda del grupo no puede ser VES ni Unidad VI.'
      return
    end

    unless allowed_group_currency_codes.include?(currency)
      redirect_to debts_path, notice: 'La moneda seleccionada no tiene una tasa registrada disponible para trabajar deudas.'
      return
    end

    active_group_debts = active_receivable_group_debts(cliente_id: cliente_id, currency: currency)

    if active_group_debts.any?
      target_debt = active_group_debts.first
      redirect_to debt_path(target_debt, group_currency: currency, group_cliente_id: cliente_id, only_active: 1,
                                         group_token: debt_group_token(target_debt))
      return
    end

    redirect_to new_debt_path(
      debt_kind: 'receivable',
      cliente_id: cliente_id,
      currency: currency,
      group_currency: currency,
      group_cliente_id: cliente_id,
      only_active: 1,
    )
  end

  def new
    if params[:debt_kind].to_s == 'payable'
      @debt = current_business.debts.new(
        debt_kind: 'payable',
        issued_on: Date.current,
        currency: 'USD',
        acreedor: params[:acreedor].to_s.strip.presence
      )
      @debt_entries_form = [default_debt_entry]
      return
    end

    # Lógica de agrupación automática
    cliente_id = params[:cliente_id]
    moneda = params[:currency] || 'USD'
    es_usdt = moneda.to_s.upcase == 'USDT'
    scope = current_business.debts.where(debt_kind: 'receivable')
    scope = scope.where(cliente_id: cliente_id) if cliente_id.present?
    scope = scope.where(currency: moneda)
    scope = scope.excluding_service_cost_records
    scope = scope.includes(:debt_payments)

    # Buscar grupo activo (no saldado)
    grupo_activo = nil
    unless es_usdt
      scope.group_by { |d| d.group_root_debt_id || d.id }.each do |root_id, deudas|
        saldo_total = deudas.sum { |d| d.balance }
        if saldo_total > 0.01
          grupo_activo = deudas
          break
        end
      end
    end

    if grupo_activo.present?
      # Usar el grupo activo existente
      @debt = grupo_activo.first
      @debt_entries_form = grupo_activo.map { |debt| debt_entry_from_record(debt) }
    else
      # Crear nuevo grupo
      @debt = current_business.debts.new(
        debt_kind: 'receivable',
        issued_on: Date.current,
        cliente_id: cliente_id,
        currency: moneda
      )
      @debt_entries_form = [default_debt_entry]
    end
  end

  def create_cashea_user_financing
    payload = cashea_user_financing_params
    line_mode = payload[:line_mode].to_s.strip.downcase
    user_name = payload[:user_name].to_s.strip
    initial_ficticia_usd = parse_decimal_currency(payload[:initial_ficticia]).to_d.round(2)
    issued_on = parse_debt_date(payload[:issued_on])

    unless CasheaUserFinancing::LINE_MODES.include?(line_mode)
      redirect_to debts_path, alert: 'La linea seleccionada no es valida.'
      return
    end

    if user_name.blank?
      redirect_to debts_path, alert: 'Debes indicar el nombre del usuario acreedor.'
      return
    end

    if issued_on.blank?
      redirect_to debts_path, alert: 'Debes indicar una fecha de emision valida.'
      return
    end

    installments = normalized_cashea_user_financing_installments(payload[:installments], line_mode: line_mode)
    if installments.blank?
      redirect_to debts_path, alert: 'Debes completar las cuotas requeridas para la linea seleccionada.'
      return
    end

    payable_group_token = generate_debt_group_token
    cashea_cliente = find_or_create_cashea_financing_cliente!
    receivable_group_debts = active_receivable_group_debts(cliente_id: cashea_cliente.id, currency: 'USD')
    receivable_group_token = receivable_group_debts.any? ? debt_group_token(receivable_group_debts.first) : generate_debt_group_token

    created_payable_debts = []
    created_receivable_debts = []
    financing_record = nil

    Debt.transaction do
      installments.each_with_index do |entry, index|
        quota_number = index + 1
        quota_total = installments.size

        payable_debt = current_business.debts.create!(
          debt_kind: 'payable',
          name: "Financiamiento Cashea Usuario - Cuota #{quota_number}",
          description: "Financiamiento Cashea Usuario - Cuota #{quota_number}/#{quota_total} (Linea #{line_mode}) [CASHEA_USER_FINANCING]",
          amount: entry[:amount],
          currency: 'USD',
          issued_on: issued_on,
          due_on: entry[:due_on],
          acreedor: user_name,
          group_token: payable_group_token,
        )
        created_payable_debts << payable_debt

        receivable_debt = current_business.debts.create!(
          debt_kind: 'receivable',
          name: "Cuota Cashea Usuario - #{user_name}",
          description: "Cuota Cashea Usuario #{user_name} - #{quota_number}/#{quota_total} (Linea #{line_mode}) [CASHEA] [CASHEA_USER_FINANCING]",
          amount: entry[:amount],
          currency: 'USD',
          issued_on: issued_on,
          due_on: entry[:due_on],
          cliente_id: cashea_cliente.id,
          group_token: receivable_group_token,
        )
        created_receivable_debts << receivable_debt
      end

      financing_record = current_business.cashea_user_financings.create!(
        created_by: Current.user,
        user_name: user_name,
        line_mode: line_mode,
        initial_ficticia_usd: initial_ficticia_usd,
        payable_group_token: payable_group_token,
        receivable_group_token: receivable_group_token,
        installments: installments.each_with_index.map do |entry, index|
          {
            position: index + 1,
            amount_usd: entry[:amount].to_d.round(2).to_s('F'),
            due_on: entry[:due_on].iso8601,
            payable_debt_id: created_payable_debts[index]&.id,
            receivable_debt_id: created_receivable_debts[index]&.id,
          }
        end,
      )

      marker = "[CASHEA_USER_FINANCING_ID:#{financing_record.id}]"
      created_payable_debts.each { |debt| debt.update!(description: "#{debt.description} #{marker}".strip) }
      created_receivable_debts.each { |debt| debt.update!(description: "#{debt.description} #{marker}".strip) }
    end

    notice = "Financiamiento Cashea Usuario creado: #{created_payable_debts.size} deuda(s) por pagar y #{created_receivable_debts.size} deuda(s) por cobrar en Cashea."
    redirect_to debts_path, notice: notice
  rescue ActiveRecord::RecordInvalid => e
    redirect_to debts_path, alert: e.record&.errors&.full_messages&.to_sentence.presence || e.message
  end

  def create
    @debt_entries_form = debt_entries_form_params
    normalized_entries = normalized_debt_entries
    shared_attrs = shared_debt_params
    @debt = current_business.debts.new(shared_attrs)

    if shared_attrs[:debt_kind] == 'receivable' && shared_attrs[:cliente_id].blank?
      @debt = current_business.debts.new(shared_attrs)
      @debt.errors.add(:base, 'Debes seleccionar un cliente para registrar la deuda.')
      render :new, status: :unprocessable_entity
      return
    end

    if shared_attrs[:debt_kind] == 'payable' && shared_attrs[:acreedor].to_s.strip.blank?
      @debt = current_business.debts.new(shared_attrs)
      @debt.errors.add(:base, 'Debes indicar el acreedor para registrar la deuda por pagar.')
      render :new, status: :unprocessable_entity
      return
    end

    if normalized_entries.any? { |entry| blocked_group_currency?(entry[:currency]) && !entry[:loan_enabled] }
      @debt = current_business.debts.new(shared_attrs)
      @debt.errors.add(:base, 'No puedes registrar deudas en VES ni en Unidad VI como moneda del grupo.')
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence)
      return
    end

    if normalized_entries.any? do |entry|
         currency_code = entry[:currency].to_s.upcase
         !allowed_group_currency_codes.include?(currency_code) && !entry[:loan_enabled]
       end
      @debt = current_business.debts.new(shared_attrs)
      @debt.errors.add(:base, 'La moneda seleccionada no tiene una tasa registrada disponible para registrar la deuda.')
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence)
      return
    end

    conversion_ok = convert_entry_amounts_to_group_currency!(normalized_entries)
    unless conversion_ok
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence)
      return
    end

    unless normalize_loan_entries_to_usd!(normalized_entries)
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence)
      return
    end

    if params[:edit_debt_id].present?
      handle_inline_edit_from_show(normalized_entries, shared_attrs)
      return
    end

    if normalized_entries.empty?
      @debt = current_business.debts.new(shared_attrs)
      @debt.errors.add(:base, 'Debes agregar al menos una deuda con monto, moneda y fecha de emision.')
      render :new, status: :unprocessable_entity
      return
    end

    # Buscar grupo activo (no saldado) para el cliente y moneda.
    cliente_id = shared_attrs[:cliente_id]
    moneda = normalized_entries.first&.dig(:currency).presence || 'USD'
    active_group_debts = if shared_attrs[:debt_kind] == 'receivable'
                           active_receivable_group_debts(cliente_id: cliente_id, currency: moneda)
                         elsif payable_grouping_allowed_for_entries?(normalized_entries)
                           active_payable_group_debts(
                             acreedor: shared_attrs[:acreedor],
                             cliente_id: shared_attrs[:cliente_id],
                             currency: moneda,
                           )
                         else
                           []
                         end
    group_token = active_group_debts.any? ? debt_group_token(active_group_debts.first) : generate_debt_group_token

    debts_to_create = normalized_entries.each_with_index.map do |entry, index|
      attrs = shared_attrs.merge(debt_attributes_from_entry(entry))
      attrs[:name] = debt_name_for_entry(index, entry[:description])
      attrs[:group_token] = group_token if Debt.column_names.include?('group_token')
      current_business.debts.new(attrs)
    end

    @debt = debts_to_create.first

    invalid_rows = false
    debts_to_create.each_with_index do |debt, index|
      next if debt.valid?

      invalid_rows = true
      debt.errors.full_messages.each do |message|
        @debt.errors.add(:base, "Deuda #{index + 1}: #{message}")
      end
    end

    invalid_rows = true unless validate_loan_entries(normalized_entries, shared_attrs[:debt_kind])

    if invalid_rows
      render :new, status: :unprocessable_entity
      return
    end

    success = false
    Debt.transaction do
      debts_to_create.each(&:save!)

      success = record_loan_disbursements(debts_to_create, normalized_entries)
      raise ActiveRecord::Rollback unless success

      if register_payment_now?
        success = record_initial_payments(debts_to_create)
        raise ActiveRecord::Rollback unless success
      else
        success = true
      end
    end

    if success
      notice = debts_to_create.size == 1 ? 'Deuda creada exitosamente.' : "#{debts_to_create.size} deudas creadas exitosamente."
      redirect_to_show_or_index(notice: notice, fallback_debt: debts_to_create.first)
    else
      render :new, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordInvalid
    render :new, status: :unprocessable_entity
  end

  def show
    @debt = group_root_for(@debt)
    grouped_debts = debts_for_show(@debt)
    @grouped_debts = sort_debts(grouped_debts).uniq { |item| item.id }
    ActiveRecord::Associations::Preloader.new(
      records: @grouped_debts,
      associations: :debt_payments
    ).call
    @show_group_currencies = @grouped_debts.map { |debt| debt.currency.to_s.upcase }.uniq
    @show_group_currency = params[:group_currency].to_s.upcase.presence || @debt.currency.to_s.upcase
    @show_weekly_summary_enabled = cashea_group_for_show?(@debt)
    @show_debt_limit = GROUP_ROWS_PAGE_SIZE
    @show_payment_limit = GROUP_PAYMENTS_PAGE_SIZE
    @show_next_debt_offset = nil
    @show_next_payment_offset = nil

    payments_scope = DebtPayment.where(debt_id: @grouped_debts.map(&:id))
    @show_last_payment_at = payments_scope.order(occurred_at: :desc, created_at: :desc).limit(1).pick(:occurred_at)

    payment_week_starts = @show_weekly_summary_enabled ? payment_week_starts_for_scope(payments_scope) : []
    @cashea_payment_week_starts = payment_week_starts
    @cashea_visible_payment_week_starts = @show_weekly_summary_enabled ? payment_week_starts.first(1) : []
    @cashea_next_payment_week_start = if @show_weekly_summary_enabled
                                        payment_week_starts[@cashea_visible_payment_week_starts.length]
                                      end

    ordered_payments_scope = payments_scope
                             .includes(:account, :debt)
                             .order(occurred_at: :desc, created_at: :desc)

    @payments = if @show_weekly_summary_enabled && @cashea_visible_payment_week_starts.any?
                  week_start = @cashea_visible_payment_week_starts.first
                  week_end = week_start + 6.days
                  week_scope = ordered_payments_scope.where(occurred_at: week_start..week_end)
                  @show_payments_total_count = ordered_payments_scope.count
                  week_scope
                else
                  @show_payments_total_count = ordered_payments_scope.count
                  @show_next_payment_offset = @show_payments_total_count > @show_payment_limit ? @show_payment_limit : nil
                  ordered_payments_scope.limit(@show_payment_limit)
                end

    @show_total_amount_usd_bcv = total_usd_amount(@grouped_debts)
    @show_total_paid_usd_bcv = total_usd_paid_for_debts(@grouped_debts)
    @show_total_balance_usd_bcv = total_usd_balance_for_card(@grouped_debts)
    @show_total_overpayment_usd_bcv = 0.to_d
    @show_total_overpayment_ves = 0.to_d
    @show_total_balance_ves_for_usd_group = if @show_group_currency == 'USD'
                                              conversion = CurrencyConverter.convert(
                                                amount: @show_total_balance_usd_bcv,
                                                from_currency: 'USD',
                                                to_currency: 'VES',
                                                on_date: Date.current
                                              )
                                              conversion&.dig(:amount).to_d.round(2)
                                            else
                                              0.to_d
                                            end
    # Total balance in the group's native currency (used for non-USD groups like USDT, EUR)
    @show_total_balance_in_group_currency = if @show_group_currency.to_s.upcase == 'USD'
                                              0.to_d
                                            else
                                              @grouped_debts.sum do |debt|
                                                paid = debt.debt_payments.loaded? ? debt.debt_payments.sum { |p| p.amount_in_debt_currency.to_d } : debt.debt_payments.to_a.sum { |p| p.amount_in_debt_currency.to_d }
                                                (debt.amount.to_d - paid)
                                              end.round(2)
                                            end
    group_is_usdt = @show_group_currency.to_s.upcase == 'USDT'
    effective_allocations = effective_usd_bcv_allocations_for_group(@grouped_debts)
    effective_native_allocations = group_is_usdt ? effective_native_allocations_for_group(@grouped_debts) : {}
    @show_last_activity_at = group_last_activity_at_for(@grouped_debts)
    @show_overdue_count = @grouped_debts.count do |debt|
      balance_for_overdue = if group_is_usdt
                              effective_native_allocations.dig(debt.id, :balance).to_d
                            else
                              effective_allocations.dig(debt.id, :balance).to_d
                            end
      balance_for_overdue > 0.01.to_d && debt.due_on.present? && debt.due_on <= Date.current
    end
    @can_register_group_payment = current_user_admin? || current_user_manager?
    @show_payment_rows = build_show_payment_rows(payments: @payments)

    if @debt.payable?
      excess_rows = @show_payment_rows.select { |row| row[:is_excess] }
      @show_total_overpayment_usd_bcv = excess_rows.sum { |row| row[:equivalent_usd_bcv].to_d }.round(2)
      @show_total_overpayment_ves = excess_rows.sum do |row|
        extra_payment = row[:payment]
        CurrencyConverter.convert(
          amount: extra_payment.amount.to_d,
          from_currency: extra_payment.currency,
          to_currency: 'VES',
          on_date: extra_payment.occurred_at,
        )&.dig(:amount).to_d
      end.round(2)
    end

    debt_rows_source = @grouped_debts
    if @show_weekly_summary_enabled
      @cashea_debt_week_starts = @grouped_debts.map { |debt| debt_week_start_for(debt) }.uniq.sort.reverse
      @cashea_visible_debt_week_starts = @cashea_debt_week_starts.first(1)
      @cashea_next_debt_week_start = @cashea_debt_week_starts[@cashea_visible_debt_week_starts.length]
      debt_rows_source = @grouped_debts.select do |debt|
        @cashea_visible_debt_week_starts.include?(debt_week_start_for(debt))
      end
      @show_debts_total_count = @grouped_debts.size
    else
      @show_debts_total_count = @grouped_debts.size
      @show_next_debt_offset = @show_debts_total_count > @show_debt_limit ? @show_debt_limit : nil
      debt_rows_source = @grouped_debts.first(@show_debt_limit)
    end

    @show_debt_rows = build_show_debt_rows(
      grouped_debts: debt_rows_source,
      group_is_usdt: group_is_usdt,
      effective_allocations: effective_allocations,
      effective_native_allocations: effective_native_allocations,
      weekly_summary_enabled: @show_weekly_summary_enabled,
    )

    if @show_weekly_summary_enabled
      @show_debt_rows_visible = @show_debt_rows
      @show_payment_rows_visible = @show_payment_rows
    else
      @show_debt_rows_visible = @show_debt_rows
      @show_payment_rows_visible = @show_payment_rows
    end

    @intercompany_group_payment_mode = intercompany_group_payment_mode?(@grouped_debts)
    @intercompany_mirror_business = intercompany_mirror_business_for(@grouped_debts)
    @payment_accounts = payment_accounts_for_group_currency(
      @show_group_currency,
      include_inactive_fallback: @intercompany_group_payment_mode
    )
    @intercompany_mirror_accounts = intercompany_mirror_accounts_for(@intercompany_mirror_business)
    @currency_rates_to_ves = @payment_accounts.map(&:currency).uniq.each_with_object({}) do |currency, hash|
      hash[currency] = CurrencyConverter.rate_to_ves(currency, on_date: Date.current).to_d.to_f
    end
    @currency_rates_to_ves['USD'] ||= CurrencyConverter.rate_to_ves('USD', on_date: Date.current).to_d.to_f
    @currency_rates_to_ves['VES'] = 1.0

    @loan_accounts = loan_accounts_for_group_currency(@show_group_currency)
    @show_currency_options = [@show_group_currency]
    @transfer_target_businesses = transfer_target_businesses
    @transfer_source_client_sentinel = TRANSFER_SOURCE_CLIENT_SENTINEL
  end

  def cashea_week_rows
    @debt = group_root_for(@debt)
    grouped_debts = sort_debts(debts_for_show(@debt)).uniq { |item| item.id }
    show_group_currency = params[:group_currency].to_s.upcase.presence || @debt.currency.to_s.upcase

    unless cashea_group_for_show?(@debt)
      render json: { error: 'Este grupo no usa carga semanal de Cashea.' }, status: :unprocessable_entity
      return
    end

    week_start = parse_week_start_param(params[:week_start])
    if week_start.blank?
      render json: { error: 'Semana invalida.' }, status: :unprocessable_entity
      return
    end

    week_end = week_start + 6.days
    section = params[:section].to_s

    response_payload = {}

    if section.blank? || section == 'debts'
      group_is_usdt = show_group_currency.to_s.upcase == 'USDT'
      effective_allocations = effective_usd_bcv_allocations_for_group(grouped_debts)
      effective_native_allocations = group_is_usdt ? effective_native_allocations_for_group(grouped_debts) : {}
      week_debts = grouped_debts.select { |debt| debt_week_start_for(debt) == week_start }
      debt_rows = build_show_debt_rows(
        grouped_debts: week_debts,
        group_is_usdt: group_is_usdt,
        effective_allocations: effective_allocations,
        effective_native_allocations: effective_native_allocations,
        weekly_summary_enabled: true,
      )

      week_rows = debt_rows
      week_starts = grouped_debts.map { |debt| debt_week_start_for(debt) }.uniq.sort.reverse
      next_week_start = week_starts.find { |date| date < week_start }

      response_payload[:debt_rows_by_currency] = week_rows.group_by { |row| row[:debt].currency.to_s.upcase }.each_with_object({}) do |(currency, currency_rows), hash|
        hash[currency] = render_to_string(
          partial: 'debts/debt_rows',
          formats: [:html],
          locals: {
            rows: currency_rows,
            summary_rows: week_rows,
            is_usdt: currency == 'USDT',
            customer_debt_view: current_user_customer_mode?,
            weekly_summary_enabled: true,
          },
        )
      end
      response_payload[:next_debt_week_start] = next_week_start&.iso8601
      response_payload[:loaded_debt_count] = week_rows.size
    end

    if section.blank? || section == 'payments'
      payments_scope = DebtPayment.where(debt_id: grouped_debts.map(&:id))
      week_starts = payment_week_starts_for_scope(payments_scope)
      next_week_start = week_starts.find { |date| date < week_start }
      payments = payments_scope
                 .where(occurred_at: week_start..week_end)
                 .includes(:account, :debt)
                 .order(occurred_at: :desc, created_at: :desc)
      payment_rows = build_show_payment_rows(payments: payments)
      week_rows = payment_rows

      response_payload[:payment_rows_html] = render_to_string(
        partial: 'debts/payment_rows',
        formats: [:html],
        locals: {
          rows: week_rows,
          group_is_usdt: show_group_currency.to_s.upcase == 'USDT',
        },
      )
      response_payload[:next_payment_week_start] = next_week_start&.iso8601
      response_payload[:loaded_payment_count] = week_rows.size
    end

    render json: response_payload
  rescue ArgumentError
    render json: { error: 'Semana invalida.' }, status: :unprocessable_entity
  end

  def group_rows
    @debt = group_root_for(@debt)
    grouped_debts = sort_debts(debts_for_show(@debt)).uniq { |item| item.id }
    show_group_currency = params[:group_currency].to_s.upcase.presence || @debt.currency.to_s.upcase

    if cashea_group_for_show?(@debt)
      render json: { error: 'Este grupo usa carga semanal de Cashea.' }, status: :unprocessable_entity
      return
    end

    section = params[:section].to_s
    offset = parse_group_rows_offset(params[:offset])
    response_payload = {}

    if section.blank? || section == 'debts'
      group_is_usdt = show_group_currency.to_s.upcase == 'USDT'
      effective_allocations = effective_usd_bcv_allocations_for_group(grouped_debts)
      effective_native_allocations = group_is_usdt ? effective_native_allocations_for_group(grouped_debts) : {}

      page_debts = grouped_debts.drop(offset).first(GROUP_ROWS_PAGE_SIZE)
      debt_rows = build_show_debt_rows(
        grouped_debts: page_debts,
        group_is_usdt: group_is_usdt,
        effective_allocations: effective_allocations,
        effective_native_allocations: effective_native_allocations,
        weekly_summary_enabled: false,
      )

      response_payload[:debt_rows_by_currency] = debt_rows.group_by { |row| row[:debt].currency.to_s.upcase }.each_with_object({}) do |(currency, currency_rows), hash|
        hash[currency] = render_to_string(
          partial: 'debts/debt_rows',
          formats: [:html],
          locals: {
            rows: currency_rows,
            summary_rows: debt_rows,
            is_usdt: currency == 'USDT',
            customer_debt_view: current_user_customer_mode?,
            weekly_summary_enabled: false,
          },
        )
      end

      loaded = offset + page_debts.size
      response_payload[:next_debt_offset] = loaded < grouped_debts.size ? loaded : nil
      response_payload[:loaded_debt_count] = debt_rows.size
    end

    if section.blank? || section == 'payments'
      payments_scope = DebtPayment.where(debt_id: grouped_debts.map(&:id))
                                .includes(:account, :debt)
                                .order(occurred_at: :desc, created_at: :desc)
      page_payments = payments_scope.offset(offset).limit(GROUP_PAYMENTS_PAGE_SIZE)
      payment_rows = build_show_payment_rows(payments: page_payments)

      response_payload[:payment_rows_html] = render_to_string(
        partial: 'debts/payment_rows',
        formats: [:html],
        locals: {
          rows: payment_rows,
          group_is_usdt: show_group_currency.to_s.upcase == 'USDT',
        },
      )

      total_count = payments_scope.count
      loaded = offset + payment_rows.size
      response_payload[:next_payment_offset] = loaded < total_count ? loaded : nil
      response_payload[:loaded_payment_count] = payment_rows.size
    end

    render json: response_payload
  end

  def transfer_destination_clients
    destination_business = transfer_target_businesses.find_by(id: params[:destination_business_id])
    if destination_business.blank?
      render json: { error: 'Negocio destino no valido.' }, status: :unprocessable_entity
      return
    end

    clientes = destination_business.clientes.order(:name).map do |cliente|
      {
        id: cliente.id,
        name: cliente.name,
        document: cliente.document_label,
      }
    end

    render json: { clientes: clientes }
  end

  def transfer_group
    destination_business = transfer_target_businesses.find_by(id: transfer_group_params[:destination_business_id])
    if destination_business.blank?
      return redirect_back_with_transfer_error('Selecciona un negocio destino valido.')
    end

    group_debts = sort_debts(debts_for_show(@debt)).uniq { |item| item.id }
    if group_debts.blank?
      return redirect_back_with_transfer_error('No se encontro un grupo de deudas para transferir.')
    end

    selected_destination_cliente_id = transfer_group_params[:destination_cliente_id].to_s.strip
    transfer_source_cliente_selected = selected_destination_cliente_id == TRANSFER_SOURCE_CLIENT_SENTINEL
    source_cliente = resolve_source_cliente_for_transfer(group_debts)

    if transfer_source_cliente_selected && group_debts.any?(&:receivable?) && source_cliente.blank?
      return redirect_back_with_transfer_error('No se pudo identificar el cliente origen para transferirlo al negocio destino.')
    end

    destination_cliente = resolve_destination_cliente_for_transfer(
      destination_business: destination_business,
      source_cliente: source_cliente,
      selected_cliente_id: selected_destination_cliente_id,
    )

    if group_debts.any?(&:receivable?) && destination_cliente.blank?
      return redirect_back_with_transfer_error('Debes seleccionar o transferir un cliente para mover deudas por cobrar.')
    end

    moved_debts_count = 0
    moved_payments_count = 0
    source_group_token = resolved_source_group_token_for_transfer(group_debts)

    Debt.transaction do
      destination_group_debts = build_destination_transfer_group_debts(
        destination_business: destination_business,
        destination_cliente: destination_cliente,
        source_debts: group_debts,
      )

      destination_group_token = resolved_destination_group_token_for_transfer(
        destination_group_debts: destination_group_debts,
        source_debts: group_debts,
        preferred_source_token: source_group_token,
      )

      group_debts.each do |debt|
        moved_debts_count += 1
        debt.update!(
          business_id: destination_business.id,
          cliente_id: destination_cliente_for_debt_kind(destination_cliente, debt),
          group_token: destination_group_token,
          mirror_debt_id: nil,
          mirror_account_id: nil,
          mirror_sync_enabled: false,
        )
      end

      moved_group_debts = Debt.where(id: group_debts.map(&:id)).includes(:debt_payments).to_a
      moved_group_payments = moved_group_debts.flat_map(&:debt_payments)
      moved_group_payments.sort_by! { |payment| payment_sort_key_for_transfer(payment) }

      destination_group_after_transfer = build_destination_transfer_group_debts(
        destination_business: destination_business,
        destination_cliente: destination_cliente,
        source_debts: moved_group_debts,
      )
      ordered_destination_debts = sort_debts(destination_group_after_transfer)

      moved_group_payments.each do |payment|
        target_debt = next_destination_debt_for_payment_transfer(ordered_destination_debts)
        next if target_debt.blank?

        transfer_account = debt_transfer_virtual_account_for(
          business: destination_business,
          currency: payment.currency,
        )

        payment.notes = [payment.notes.to_s, "[TRANSFER_NO_MOVEMENT]", "[TRANSFER_FROM_BUSINESS:#{current_business.id}]"].reject(&:blank?).join(' ')

        new_account_id = transfer_account.present? ? transfer_account.id : payment.account_id

        payment.update!(
          debt_id: target_debt.id,
          account_id: new_account_id,
          payment_method: nil,
        )
        moved_payments_count += 1
      end

      moved_scope = Debt.where(id: group_debts.map(&:id), business_id: destination_business.id)
      if moved_scope.count != group_debts.size
        raise ActiveRecord::RecordInvalid.new(@debt), 'No se pudieron mover todas las deudas al negocio destino.'
      end

      receivable_debts_count = group_debts.count(&:receivable?)
      if receivable_debts_count.positive?
        assigned_receivable_count = moved_scope.where(debt_kind: 'receivable', cliente_id: destination_cliente&.id).count
        if assigned_receivable_count != receivable_debts_count
          raise ActiveRecord::RecordInvalid.new(@debt), 'No se pudo asociar correctamente el cliente transferido a todas las deudas por cobrar.'
        end
      end
    end

    redirect_to debts_path,
                notice: "Transferencia completada: #{moved_debts_count} deudas y #{moved_payments_count} pagos movidos a #{destination_business.name}."
  rescue ActiveRecord::RecordInvalid => e
    redirect_back_with_transfer_error(e.message)
  end

  def edit
    redirect_to debt_path(@debt), notice: 'La edicion desde esta vista ya no esta disponible.'
  end

  def update
    @debt = group_root_for(@debt)
    @debt_entries_form = debt_entries_form_params
    normalized_entries = normalized_debt_entries
    shared_attrs = shared_debt_params

    unless normalize_loan_entries_to_usd!(normalized_entries)
      redirect_to debt_path(@debt), notice: @debt.errors.full_messages.to_sentence
      return
    end

    if normalized_entries.empty?
      @debt.errors.add(:base, 'Debes agregar al menos una deuda con monto, moneda y fecha de emision.')
      redirect_to debt_path(@debt), notice: @debt.errors.full_messages.to_sentence
      return
    end

    existing_group_debts = editable_active_debts_for(@debt)
    existing_by_id = existing_group_debts.index_by(&:id)
    grouped_after_update = normalized_entries.size > 1
    group_name = grouped_debt_name(
      @debt.display_name,
      @debt.id,
      grouped_after_update
    )

    debts_to_save = normalized_entries.each_with_index.map do |entry, index|
      debt = existing_by_id[entry[:debt_id].to_i] || current_business.debts.new

      if debt.venta_id.present?
        # Las deudas provenientes de ventas no se editan desde deudas.
        debt.assign_attributes(shared_attrs.merge(
          amount: debt.amount,
          currency: debt.currency,
          issued_on: debt.issued_on,
          due_on: debt.due_on,
          description: debt.description
        ))
      else
        debt.assign_attributes(shared_attrs.merge(debt_attributes_from_entry(entry)))
      end

      debt.name = group_name
      if debt.respond_to?(:group_token) && @debt.respond_to?(:group_token)
        debt.group_token ||= @debt.group_token.presence || debt_group_token(@debt)
      end
      debt
    end

    submitted_ids = normalized_entries.map { |entry| entry[:debt_id].to_i }.select(&:positive?)
    debts_to_remove = existing_group_debts.reject { |debt| submitted_ids.include?(debt.id) }
    @debt = debts_to_save.first

    invalid_rows = false

    debts_to_save.each_with_index do |debt, index|
      next if debt.valid?

      invalid_rows = true
      debt.errors.full_messages.each do |message|
        @debt.errors.add(:base, "Deuda #{index + 1}: #{message}")
      end
    end

    debts_to_remove.each_with_index do |debt, index|
      if debt.venta_id.present?
        invalid_rows = true
        @debt.errors.add(:base,
                         "No puedes eliminar la deuda #{normalized_entries.size + index + 1} porque proviene de una venta.")
        next
      end

      next unless debt.debt_payments.exists?

      invalid_rows = true
      @debt.errors.add(:base,
                       "No puedes eliminar la deuda #{normalized_entries.size + index + 1} porque tiene pagos registrados.")
    end

    invalid_rows = true unless validate_loan_entries(normalized_entries, shared_attrs[:debt_kind])

    if invalid_rows
      redirect_to debt_path(@debt), notice: @debt.errors.full_messages.to_sentence
      return
    end

    success = false

    Debt.transaction do
      debts_to_save.each(&:save!)
      debts_to_remove.each do |debt|
        remove_loan_primary_movements_for_debt!(debt)
        remove_loan_commission_records_for_debt!(debt)
        next unless debt.persisted?

        debt.destroy!
      end

      success = record_loan_disbursements(debts_to_save, normalized_entries)
      raise ActiveRecord::Rollback unless success

      if register_payment_now?
        success = record_initial_payments(debts_to_save)
        raise ActiveRecord::Rollback unless success
      else
        success = true
      end
    end

    if success
      notice = if debts_to_save.size > 1
                 "Deuda actualizada. El registro ahora tiene #{debts_to_save.size} deudas asociadas."
               else
                 'Deuda actualizada exitosamente.'
               end

      redirect_to debts_path, notice: notice
    else
      redirect_to debt_path(@debt), notice: @debt.errors.full_messages.to_sentence.presence || 'No se pudo actualizar la deuda.'
    end
  rescue ActiveRecord::RecordInvalid
    redirect_to debt_path(@debt), notice: @debt.errors.full_messages.to_sentence.presence || 'No se pudo actualizar la deuda.'
  end

  def destroy
    original_debt = @debt
    grouped_debts = debts_in_same_edit_group(group_root_for(@debt))
    delete_group = params[:delete_scope].to_s == 'group'
    debts_to_delete = (delete_group ? grouped_debts : [original_debt]).uniq(&:id)

    if debts_to_delete.any? { |debt| debt.receivable? && debt.cashea_user_financing? }
      message = 'Las deudas por cobrar creadas por Financiamiento Cashea - Usuario no se pueden eliminar manualmente. Elimina el grupo por pagar correspondiente para borrarlas en cascada.'
      respond_to do |format|
        format.json { render json: { error: message }, status: :unprocessable_entity }
        format.html { redirect_after_debt_destroy(notice: message, delete_group: delete_group) }
      end
      return
    end

    if original_debt.payable? && original_debt.cashea_user_financing? && !delete_group
      message = 'Este registro de Financiamiento Cashea - Usuario solo puede eliminarse por grupo para mantener la consistencia con sus deudas por cobrar enlazadas.'
      respond_to do |format|
        format.json { render json: { error: message }, status: :unprocessable_entity }
        format.html { redirect_after_debt_destroy(notice: message, delete_group: delete_group) }
      end
      return
    end

    financing_records = cashea_user_financing_records_for_payable_group(debts_to_delete)
    cascade_receivable_debts = delete_group ? linked_receivable_debts_for_cashea_user_financing(financing_records) : []
    debts_to_delete = (debts_to_delete + cascade_receivable_debts).uniq(&:id)

    deleted_debt_ids = debts_to_delete.flat_map do |debt|
      [debt.id, *linked_loan_commission_debt_ids_for_origin(debt)]
    end.compact.uniq

    remove_movements = params[:delete_mode].to_s == 'with_movements'
    force_preserve_group_payments = debts_to_delete.any? { |debt| debt.receivable? && cashea_group_for_show?(debt) }
    remove_movements = false if force_preserve_group_payments
    movements_to_remove = remove_movements ? linked_account_movements_for_debts(debts_to_delete) : []
    reassigned_payments_count = 0

    Debt.transaction do
      debts_to_delete.each do |debt|
        remove_loan_primary_movements_for_debt!(debt) unless remove_movements
        remove_loan_commission_records_for_debt!(debt)
      end

      unless remove_movements
        reassigned_payments_count = reassign_deleted_debt_payments!(
          debts_to_delete: debts_to_delete,
          grouped_debts: grouped_debts,
        )
      end

      movements_to_remove.each(&:destroy!)
      debts_to_delete.each do |debt|
        next unless debt.persisted?

        debt.destroy!
      end

      financing_records.each do |record|
        next unless record.persisted?

        record.destroy!
      end
    end

    notice = debts_to_delete.size > 1 ? "#{debts_to_delete.size} deudas eliminadas." : 'Deuda eliminada.'
    notice = if remove_movements
               "#{notice} #{movements_to_remove.size} movimientos de cuenta eliminados."
             else
               "#{notice} Los movimientos en cuentas se conservaron."
             end
    if reassigned_payments_count.positive?
      notice = "#{notice} #{reassigned_payments_count} pagos reasignados al resto del grupo."
    end
    if force_preserve_group_payments
      notice = "#{notice} En grupos Cashea se conservan y reasignan los pagos del grupo."
    end

    respond_to do |format|
      format.json do
        show_params = {
          group_currency: params[:group_currency].presence,
          group_cliente_id: params[:group_cliente_id].presence,
          only_active: params[:only_active].presence,
          group_token: params[:group_token].presence
        }.compact

        render json: {
          message: notice,
          deleted_debt_ids: deleted_debt_ids,
          deleted_count: deleted_debt_ids.size,
          delete_group: delete_group,
          refresh_url: debt_refresh_url_after_destroy(show_params: show_params, delete_group: delete_group),
        }
      end
      format.html { redirect_after_debt_destroy(notice: notice, delete_group: delete_group) }
    end
  rescue ActiveRecord::RecordInvalid => e
    error_message = e.record&.errors&.full_messages&.to_sentence.presence || e.message

    respond_to do |format|
      format.json { render json: { error: error_message }, status: :unprocessable_entity }
      format.html { redirect_after_debt_destroy(notice: error_message, delete_group: delete_group) }
    end
  end

  def create_cliente
    cliente = current_business.clientes.new(quick_cliente_params)
    cliente.document_type = 'V' if cliente.document_type.blank?

    if cliente.phone.blank?
      render json: { error: 'El telefono es obligatorio.' }, status: :unprocessable_entity
      return
    end

    if cliente.save
      render json: {
        id: cliente.id,
        name: cliente.name,
        document: cliente.document_label,
        phone: cliente.phone
      }, status: :created
    else
      render json: { error: cliente.errors.full_messages.to_sentence }, status: :unprocessable_entity
    end
  end

  private

  def ensure_can_transfer_debt!
    return if current_user_admin?

    deny_access('Solo el administrador puede transferir deudas entre negocios.')
  end

  def ensure_can_create_debt!
    return if can_manage_action?(:create_debt)

    deny_access('No tienes permiso para crear deudas.')
  end

  def ensure_can_edit_debt!
    return if can_manage_action?(:edit_debt)

    deny_access('No tienes permiso para editar deudas.')
  end

  def ensure_can_destroy_debt!
    return if can_manage_action?(:destroy_debt)

    deny_access('No tienes permiso para eliminar deudas.')
  end

  def set_debt
    scope = current_business.debts.excluding_service_cost_records

    if current_user_customer_mode?
      customer_clientes = current_customer_clientes
      scope = customer_clientes.exists? ? scope.where(debt_kind: 'receivable', cliente_id: customer_clientes.select(:id)) : scope.none
    end

    @debt = scope.find(params[:id])
  end

  def current_customer_clientes
    return Cliente.none unless current_user_customer_mode?

    user_name = Current.user&.full_name.to_s.strip
    user_name = Current.user&.username.to_s.strip if user_name.blank?
    return Cliente.none if user_name.blank?

    current_business.clientes.where('LOWER(name) = ?', user_name.downcase)
  end

  def load_parties
    @clientes = current_business.clientes.order(:name)
  end

  def load_accounts
    @accounts = current_business.accounts.where(active: true).where.not(account_type: 'cashea').ordered_by_group_and_name
  end

  def load_currency_rates
    @currency_rates_to_ves = Account::CURRENCIES.keys.each_with_object({}) do |currency, hash|
      hash[currency] = CurrencyConverter.rate_to_ves(currency).to_d.to_f
    end
    @currency_rates_to_ves['VES'] = 1.0
  end

  def debt_params
    params.require(:debt).permit(
      :name,
      :description,
      :debt_kind,
      :amount,
      :currency,
      :issued_on,
      :due_on,
      :cliente_id,
      :acreedor
    )
  end

  def cashea_user_financing_params
    params.require(:cashea_user_financing).permit(
      :user_name,
      :line_mode,
      :initial_ficticia,
      :issued_on,
      installments: %i[amount due_on]
    )
  end

  def transfer_group_params
    params.require(:debt_transfer).permit(:destination_business_id, :destination_cliente_id)
  end

  def transfer_target_businesses
    Business.where.not(id: current_business.id).order(:name)
  end

  def resolve_destination_cliente_for_transfer(destination_business:, source_cliente:, selected_cliente_id:)
    cliente_selector = selected_cliente_id.to_s.strip
    return nil if cliente_selector.blank?

    if cliente_selector == TRANSFER_SOURCE_CLIENT_SENTINEL
      return nil if source_cliente.blank?

      by_document = if source_cliente.document_number.to_s.strip.present?
                      destination_business.clientes.find_by(
                        document_type: source_cliente.document_type,
                        document_number: source_cliente.document_number,
                      )
                    end
      return by_document if by_document.present?

      return destination_business.clientes.create!(
        document_type: source_cliente.document_type,
        document_number: source_cliente.document_number,
        name: source_cliente.name,
        phone: source_cliente.phone,
        address: source_cliente.address,
        benefits_config: source_cliente.benefits_config,
      )
    end

    destination_business.clientes.find_by(id: cliente_selector.to_i)
  end

  def resolve_source_cliente_for_transfer(source_debts)
    receivable_cliente = source_debts.find(&:receivable?)&.cliente
    return receivable_cliente if receivable_cliente.present?

    any_cliente = source_debts.map(&:cliente).compact.first
    return any_cliente if any_cliente.present?

    return nil unless @debt.cliente_id.present?

    Cliente.find_by(id: @debt.cliente_id)
  end

  def destination_cliente_for_debt_kind(destination_cliente, debt)
    return destination_cliente&.id if debt.receivable?

    destination_cliente&.id
  end

  def build_destination_transfer_group_debts(destination_business:, destination_cliente:, source_debts:)
    sample_debt = source_debts.first
    return [] if sample_debt.blank?

    scope = destination_business.debts.excluding_service_cost_records.where(debt_kind: sample_debt.debt_kind)
    if sample_debt.receivable?
      scope = scope.where(currency: group_scope_currencies_for(currency: sample_debt.currency, debt_kind: sample_debt.debt_kind))
      scope = scope.where(cliente_id: destination_cliente&.id)
      scope = scope.where("debts.description IS NULL OR debts.description NOT LIKE ?", "%[IC_MIRROR]%")
    else
      scope = scope.where(currency: sample_debt.currency)
      scope = scope.where("LOWER(COALESCE(acreedor, '')) = ?", sample_debt.acreedor.to_s.strip.downcase)
      scope = scope.where(cliente_id: destination_cliente&.id) if destination_cliente.present?
      scope = scope.where(cliente_id: nil) if destination_cliente.blank?
    end

    scope.includes(:debt_payments).to_a
  end

  def resolved_source_group_token_for_transfer(source_debts)
    tokens = Array(source_debts).map { |debt| debt_group_token(debt).to_s.strip }.reject(&:blank?).uniq
    return tokens.first if tokens.size == 1

    generate_debt_group_token
  end

  def resolved_destination_group_token_for_transfer(destination_group_debts:, source_debts:, preferred_source_token: nil)
    active_debts = destination_group_debts.select { |debt| debt.balance.to_d > 0.01.to_d }
    base_debts = active_debts.presence || destination_group_debts

    destination_token = base_debts.map { |debt| debt_group_token(debt).to_s.strip }.find(&:present?)
    return destination_token if destination_token.present?

    preferred_token = preferred_source_token.to_s.strip
    return preferred_token if preferred_token.present?

    source_token = source_debts.map { |debt| debt_group_token(debt).to_s.strip }.find(&:present?)
    return source_token if source_token.present?

    generate_debt_group_token
  end

  def next_destination_debt_for_payment_transfer(ordered_destination_debts)
    ordered_destination_debts.find { |debt| debt.reload.balance.to_d > 0.01.to_d } || ordered_destination_debts.first
  end

  def debt_transfer_virtual_account_for(business:, currency:)
    normalized_currency = currency.to_s.upcase

    # Do not create technical "Transferencia de deuda" accounts anymore.
    # Prefer an existing real cash_box for the business+currency, avoiding any technical transfer accounts.
    account = business
              .accounts
              .where(account_type: 'cash_box', currency: normalized_currency)
              .where.not("name LIKE ?", "%Transferencia de deuda%")
              .order(:id)
              .first
    return account if account.present?

    # Fallback: any active cash_box with the same currency.
    fallback = business.accounts.where(account_type: 'cash_box', currency: normalized_currency, active: true).order(:id).first
    return fallback if fallback.present?

    # Final fallback: any cash_box for the business.
    business.accounts.where(account_type: 'cash_box').order(:id).first
  end

  def payment_sort_key_for_transfer(payment)
    [
      payment.occurred_at || Date.new(1970, 1, 1),
      payment.created_at || Time.zone.at(0),
      payment.id.to_i,
    ]
  end

  def redirect_back_with_transfer_error(message)
    redirect_to debt_path(
      @debt,
      group_currency: params[:group_currency],
      group_cliente_id: params[:group_cliente_id],
      only_active: params[:only_active],
      group_token: params[:group_token],
    ), alert: message
  end

  def shared_debt_params
    params.require(:debt).permit(
      :debt_kind,
      :cliente_id,
      :acreedor
    )
  end

  def normalized_cashea_user_financing_installments(raw_installments, line_mode:)
    expected_count = line_mode == 'principal' ? 3 : 1

    rows = case raw_installments
           when ActionController::Parameters
             raw_installments.to_unsafe_h.sort_by { |key, _| key.to_i }.map { |_, value| value }
           when Hash
             raw_installments.sort_by { |key, _| key.to_i }.map { |_, value| value }
           when Array
             raw_installments
           else
             []
           end

    selected_rows = rows.first(expected_count)
    return [] if selected_rows.size != expected_count

    normalized = selected_rows.map.with_index do |row, index|
      row_hash = row.respond_to?(:to_unsafe_h) ? row.to_unsafe_h : (row.respond_to?(:to_h) ? row.to_h : {})
      amount = parse_decimal_currency(row_hash[:amount] || row_hash['amount']).to_d.round(2)
      due_on = parse_debt_date(row_hash[:due_on] || row_hash['due_on'])

      if amount <= 0
        @debt ||= current_business.debts.new
        @debt.errors.add(:base, "Cuota #{index + 1}: el monto debe ser mayor a cero.")
      end

      if due_on.blank?
        @debt ||= current_business.debts.new
        @debt.errors.add(:base, "Cuota #{index + 1}: la fecha de vencimiento es obligatoria.")
      end

      {
        amount: amount,
        due_on: due_on,
      }
    end

    return [] if @debt&.errors&.any?

    normalized
  end

  def parse_decimal_currency(value)
    return 0.to_d if value.nil?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.gsub(/[^\d,\.\-]/, '')
    return 0.to_d if cleaned.blank?

    normalized = if cleaned.include?(',') && cleaned.include?('.')
                   cleaned.gsub('.', '').tr(',', '.')
                 elsif cleaned.include?(',')
                   cleaned.tr(',', '.')
                 else
                   cleaned
                 end

    BigDecimal(normalized)
  rescue ArgumentError
    0.to_d
  end

  def find_or_create_cashea_financing_cliente!
    cashea_name = 'Grupo Cashea VE, C.A'
    existing = current_business.clientes.where('LOWER(name) = ?', cashea_name.downcase).order(:id).first
    return existing if existing.present?

    base_document = 900_000_000
    suffix = current_business.id.to_i % 10_000
    attempt = 0

    loop do
      document_number = (base_document + suffix + attempt).to_s.rjust(9, '0').last(9)
      phone = "04#{(attempt % 100_000_0000).to_s.rjust(9, '0')}"

      candidate = current_business.clientes.new(
        document_type: 'J',
        document_number: document_number,
        name: cashea_name,
        phone: phone,
        address: 'Cliente tecnico para financiamiento Cashea Usuario',
      )
      return candidate if candidate.save

      if candidate.errors.where(:name).blank? && candidate.errors.where(:document_number).blank?
        raise ActiveRecord::RecordInvalid.new(candidate)
      end

      attempt += 1
      raise ActiveRecord::RecordInvalid.new(candidate) if attempt > 50
    end
  end

  def debt_entries_form_params
    rows = raw_debt_entry_rows.map do |row|
      next if row.blank?

      amount = row_value(row, :amount)
      currency = row_value(row, :currency)
      issued_on = row_value(row, :issued_on)
      due_on = row_value(row, :due_on)
      description = row_value(row, :description)
      debt_id = row_value(row, :debt_id)
      venta_id = row_value(row, :venta_id)
      loan_enabled = row_value(row, :loan_enabled)
      loan_account_id = row_value(row, :loan_account_id)
      loan_reference = row_value(row, :loan_reference)
      amount_input_currency = row_value(row, :amount_input_currency)
      include_commission = row_value(row, :include_commission)
      commission_amount = row_value(row, :commission_amount)
      next if [amount, currency, issued_on, due_on].all?(&:blank?)

      {
        amount: amount,
        currency: currency,
        issued_on: issued_on,
        due_on: due_on,
        description: description,
        debt_id: debt_id,
        venta_id: venta_id,
        loan_enabled: loan_enabled,
        loan_account_id: loan_account_id,
        loan_reference: loan_reference,
        amount_input_currency: amount_input_currency,
        include_commission: include_commission,
        commission_amount: commission_amount
      }
    end.compact

    return [default_debt_entry] if rows.empty?

    rows
  end

  def handle_inline_edit_from_show(normalized_entries, shared_attrs)
    edit_debt_id = params[:edit_debt_id].to_i
    editable_debt = current_business.debts.excluding_service_cost_records.find_by(id: edit_debt_id)

    if editable_debt.blank?
      redirect_to_show_or_index(notice: 'No se encontro la deuda a editar.')
      return
    end

    if editable_debt.venta_id.present?
      redirect_to_show_or_index(notice: 'Las deudas provenientes de ventas no se editan desde este formulario.', fallback_debt: editable_debt)
      return
    end

    entry = normalized_entries.first
    if entry.blank?
      @debt = editable_debt
      @debt.errors.add(:base, 'Debes completar los datos de la deuda para editarla.')
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence, fallback_debt: editable_debt)
      return
    end

    unless normalize_loan_entries_to_usd!([entry])
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence, fallback_debt: editable_debt)
      return
    end

    @debt = editable_debt
    @debt.assign_attributes(shared_attrs.merge(debt_attributes_from_entry(entry)))

    invalid_rows = false
    unless @debt.valid?
      invalid_rows = true
      @debt.errors.full_messages.each { |message| @debt.errors.add(:base, message) }
    end

    invalid_rows = true unless validate_loan_entries([entry], shared_attrs[:debt_kind])

    if invalid_rows
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence, fallback_debt: @debt)
      return
    end

    success = false
    Debt.transaction do
      @debt.save!
      success = record_loan_disbursements([@debt], [entry])
      raise ActiveRecord::Rollback unless success
    end

    if success
      redirect_to_show_or_index(notice: 'Deuda actualizada exitosamente.', fallback_debt: @debt)
    else
      redirect_to_show_or_index(notice: @debt.errors.full_messages.to_sentence, fallback_debt: @debt)
    end
  rescue ActiveRecord::RecordInvalid
    redirect_to_show_or_index(notice: 'No se pudo actualizar la deuda.', fallback_debt: editable_debt)
  end

  def redirect_to_show_or_index(notice:, fallback_debt: nil)
    if params[:return_to_debt_id].present?
      return_debt = current_business.debts.excluding_service_cost_records.find_by(id: params[:return_to_debt_id])
      return_debt ||= fallback_debt

      if return_debt.present?
        return_params = {}
        return_params[:group_currency] = params[:return_group_currency] if params[:return_group_currency].present?
        return_params[:group_cliente_id] = params[:return_group_cliente_id] if params[:return_group_cliente_id].present?
        return_params[:only_active] = params[:return_only_active] if params[:return_only_active].present?
        return_params[:group_token] = params[:return_group_token] if params[:return_group_token].present?
        redirect_to debt_path(return_debt, return_params), notice: notice
        return
      end
    end

    if params[:return_group_currency].present? && params[:return_group_cliente_id].present?
      if fallback_debt.present?
        return_params = {
          group_currency: params[:return_group_currency],
          group_cliente_id: params[:return_group_cliente_id],
          only_active: params[:return_only_active].presence || 1,
          group_token: params[:return_group_token].presence
        }
        redirect_to debt_path(fallback_debt, return_params), notice: notice
        return
      end

      redirect_to prepare_group_debts_path(
        cliente_id: params[:return_group_cliente_id],
        currency: params[:return_group_currency]
      ), notice: notice
      return
    end

    redirect_to debts_path, notice: notice
  end

  def active_receivable_group_debts(cliente_id:, currency:)
      currencies = group_scope_currencies_for(currency: currency, debt_kind: 'receivable')

    scope = current_business
            .debts
            .excluding_service_cost_records
        .where(debt_kind: 'receivable', currency: currencies)
            .where(cliente_id: cliente_id)
        .where("debts.description IS NULL OR debts.description NOT LIKE ?", "%[IC_MIRROR]%")
            .includes(:debt_payments)

    active = scope.select { |debt| debt.balance.to_d > 0.01.to_d }
    return [] if active.empty?

    grouped = active.group_by { |debt| debt_group_token(debt) }
    selected = grouped.max_by do |_token, debts|
      debts.map { |debt| debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1) }.max
    end

    selected ? selected.last : []
  end

  def active_payable_group_debts(acreedor:, cliente_id:, currency:)
    normalized_currency = currency.to_s.strip.upcase
    return [] if normalized_currency.blank?

    scope = current_business
            .debts
            .excluding_service_cost_records
            .where(debt_kind: 'payable', currency: normalized_currency)
            .where("debts.description IS NULL OR (debts.description NOT LIKE ? AND debts.description NOT LIKE ?)",
                   "%[FACTURA_COMPRA:%", "%[PURCHASE_INVOICE:%")
            .includes(:debt_payments)

    normalized_acreedor = acreedor.to_s.strip
    if normalized_acreedor.present?
      scope = scope.where("LOWER(COALESCE(acreedor, '')) = ?", normalized_acreedor.downcase)
    elsif cliente_id.present?
      scope = scope.where(cliente_id: cliente_id)
    else
      scope = scope.where(cliente_id: nil)
    end

    active = scope.select { |debt| debt.balance.to_d > 0.01.to_d }
    return [] if active.empty?

    grouped = active.group_by { |debt| debt_group_token(debt) }
    selected = grouped.max_by do |_token, debts|
      debts.map { |debt| debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1) }.max
    end

    selected ? selected.last : []
  end

  def payable_grouping_allowed_for_entries?(entries)
    rows = Array(entries)
    return false if rows.empty?

    rows.none? do |entry|
      description = entry[:description].to_s
      purchase_invoice_origin_description?(description)
    end
  end

  def purchase_invoice_origin_description?(description)
    text = description.to_s
    text.include?('[FACTURA_COMPRA:') || text.include?('[PURCHASE_INVOICE:')
  end

  def normalized_debt_entries
    debt_entries_form_params.map do |row|
      debt_id = row[:debt_id].to_i
      {
        amount: parse_decimal(row[:amount]),
        currency: row[:currency].to_s.strip.upcase,
        amount_input_currency: row[:amount_input_currency].to_s.strip.upcase,
        issued_on: resolved_issued_on_for_current_user(
          raw_issued_on: row[:issued_on],
          debt_id: debt_id,
        ),
        due_on: parse_debt_date(row[:due_on]),
        description: row[:description].to_s.strip.presence,
        debt_id: debt_id,
        venta_id: row[:venta_id].to_i,
        loan_enabled: loan_enabled_for_current_user?(row[:loan_enabled]),
        loan_account_id: loan_enabled_for_current_user?(row[:loan_enabled]) ? row[:loan_account_id].presence : nil,
        loan_reference: row[:loan_reference].to_s.gsub(/\D/, '').slice(0, 4),
        include_commission: ActiveModel::Type::Boolean.new.cast(row[:include_commission]),
        commission_amount: parse_decimal(row[:commission_amount]).to_d.round(2)
      }
    end
  end

  def raw_debt_entry_rows
    raw = params[:debt_entries]

    rows = case raw
           when ActionController::Parameters
             raw.to_unsafe_h.sort_by { |key, _| key.to_i }.map { |_, value| value }
           when Hash
             raw.sort_by { |key, _| key.to_i }.map { |_, value| value }
           when Array
             raw
           else
             []
           end

    return rows if rows.present?

    legacy_row = {
      amount: params.dig(:debt, :amount),
      currency: params.dig(:debt, :currency),
      issued_on: params.dig(:debt, :issued_on),
      due_on: params.dig(:debt, :due_on),
      description: params.dig(:debt, :description)
    }

    if legacy_row.values.any?(&:present?)
      [legacy_row]
    else
      []
    end
  end

  def row_value(row, key)
    return '' if row.blank?

    row_hash = row.respond_to?(:to_unsafe_h) ? row.to_unsafe_h : row
    row_hash[key].presence || row_hash[key.to_s].presence || ''
  end

  def default_debt_entry
    {
      amount: '0',
      currency: 'USD',
      amount_input_currency: 'USD',
      issued_on: Date.current.strftime('%d-%m-%Y'),
      due_on: '',
      description: '',
      loan_enabled: false,
      loan_account_id: '',
      loan_reference: '',
      include_commission: false,
      commission_amount: '0'
    }
  end

  def debt_entry_from_record(debt)
    loan_movement = original_loan_account_movement_for_debt(debt)

    {
      debt_id: debt.id,
      venta_id: debt.venta_id,
      amount: debt.amount.to_d,
      currency: debt.currency,
      issued_on: (debt.issued_on || Date.current).strftime('%d-%m-%Y'),
      due_on: debt.due_on&.strftime('%d-%m-%Y'),
      description: debt.description,
      loan_enabled: loan_movement.present?,
      loan_account_id: loan_movement&.account_id
    }
  end

  def editable_active_debts_for(debt)
    scope = current_business.debts.where(debt_kind: debt.debt_kind)
    if debt.receivable?
      scope = scope.where(cliente_id: debt.cliente_id) if debt.cliente_id.present?
    else
      acreedor_value = debt.acreedor.to_s.strip
      if acreedor_value.present?
        scope = scope.where("LOWER(COALESCE(acreedor, '')) = ?", acreedor_value.downcase)
      elsif debt.cliente_id.present?
        scope = scope.where(cliente_id: debt.cliente_id)
      else
        scope = scope.where(id: debt.id)
      end
    end
    scope = scope.where(currency: debt.currency)
    scope = scope.excluding_service_cost_records.includes(:debt_payments)

    debts = debt.currency.to_s.upcase == 'USDT' ? scope.to_a : scope.select { |item| item.balance > 0.01 }
    sort_debts(debts)
  end

  def debt_attributes_from_entry(entry)
    entry.slice(:amount, :currency, :issued_on, :due_on, :description)
  end

  def debt_name_for_entry(index, description)
    return description.to_s.strip.first(80) if description.present?

    "Deuda #{index + 1}"
  end

  def register_payment_now?
    params[:register_payment].to_s == '1'
  end

  def payment_params
    params.permit(:payment_account_id, :payment_currency, :payment_amount, :payment_method, :payment_reference,
                  :payment_occurred_on)
  end

  def record_initial_payments(debts)
    account = current_business.accounts.find_by(id: payment_params[:payment_account_id])
    payment_currency = payment_params[:payment_currency].presence || account&.currency
    amount = parse_decimal(payment_params[:payment_amount])

    if account.nil? || amount <= 0 || payment_currency.blank?
      @debt.errors.add(:base, 'Completa el pago inicial para registrarlo.')
      return false
    end

    if account.account_type == 'cashea'
      @debt.errors.add(:base, 'La cuenta Cashea no puede usarse para registrar cobros/pagos de deudas.')
      return false
    end

    if account.currency != payment_currency
      @debt.errors.add(:base, 'La cuenta debe coincidir con la moneda seleccionada para el pago.')
      return false
    end

    if account.account_type == 'bank_account' && payment_params[:payment_method].blank?
      @debt.errors.add(:base, 'Selecciona el metodo de pago para cuentas bancarias.')
      return false
    end

    payment_method = payment_params[:payment_method].presence
    reference = payment_params[:payment_reference].presence
    occurred_on = parse_payment_date(payment_params[:payment_occurred_on]) || Date.current
    total_pending = total_balance_in_payment_currency(debts, payment_currency, occurred_on)

    if total_pending <= 0
      @debt.errors.add(:base, 'No hay saldo pendiente para aplicar el pago inicial.')
      return false
    end

    if amount > (total_pending + 0.01.to_d)
      @debt.errors.add(:base, 'El pago inicial excede el saldo pendiente total de las deudas creadas.')
      return false
    end

    remaining_amount = amount.to_d.round(2)
    payments_to_persist = []

    debts.each do |debt|
      break if remaining_amount <= 0

      max_for_debt = max_payment_amount_for_debt(debt, payment_currency, occurred_on)
      next if max_for_debt <= 0

      allocation = [remaining_amount, max_for_debt].min.to_d.round(2)
      next if allocation <= 0

      payment = debt.debt_payments.new(
        account: account,
        amount: allocation,
        currency: payment_currency,
        payment_method: payment_method,
        reference: reference,
        occurred_at: occurred_on
      )

      unless payment.valid?
        payment.errors.full_messages.each { |message| @debt.errors.add(:base, message) }
        return false
      end

      if payment.amount_in_debt_currency > debt.balance
        @debt.errors.add(:base, 'No se pudo distribuir el pago inicial sin exceder el saldo de una deuda.')
        return false
      end

      payments_to_persist << [debt, payment]
      remaining_amount = (remaining_amount - payment.amount.to_d).round(2)
    end

    if payments_to_persist.empty?
      @debt.errors.add(:base, 'No se pudo aplicar el pago inicial a las deudas cargadas.')
      return false
    end

    total_value = amount.to_d.round(2)
    primary_payment = payments_to_persist.first&.last
    primary_payment.movement_amount_override = total_value if primary_payment && total_value.positive?
    payments_to_persist.drop(1).each do |_debt, payment|
      payment.skip_account_movement = true
    end

    payments_to_persist.each do |_debt, payment|
      payment.save!
    end

    true
  rescue ActiveRecord::RecordInvalid => e
    @debt.errors.add(:base, e.message)
    false
  end

  def total_balance_in_payment_currency(debts, payment_currency, occurred_on = Date.current)
    debts.sum do |debt|
      conversion = CurrencyConverter.convert(
        amount: debt.balance,
        from_currency: debt.currency,
        to_currency: payment_currency,
        on_date: occurred_on
      )
      conversion&.dig(:amount).to_d
    end
  end

  def max_payment_amount_for_debt(debt, payment_currency, occurred_on = Date.current)
    conversion = CurrencyConverter.convert(
      amount: debt.balance,
      from_currency: debt.currency,
      to_currency: payment_currency,
      on_date: occurred_on
    )
    return 0.to_d if conversion.blank?

    max_amount = conversion[:amount].to_d

    3.times do
      back_conversion = CurrencyConverter.convert(
        amount: max_amount,
        from_currency: payment_currency,
        to_currency: debt.currency,
        on_date: occurred_on
      )

      return max_amount if back_conversion.present? && back_conversion[:amount].to_d <= debt.balance.to_d

      max_amount = (max_amount - 0.01.to_d).round(2)
      break if max_amount <= 0
    end

    max_amount.positive? ? max_amount : 0.to_d
  end

  def validate_loan_entries(entries, debt_kind)
    if entries.any? { |entry| entry[:loan_enabled] } && !current_user_can_manage_loan_debts?
      @debt.errors.add(:base, 'Solo administrador o encargado puede registrar deudas como prestamo.')
      return false
    end

    valid = true

    entries.each_with_index do |entry, index|
      next unless entry[:loan_enabled]

      account = eligible_loan_accounts_scope.find_by(id: entry[:loan_account_id])

      if account.blank?
        @debt.errors.add(:base, "Deuda #{index + 1}: selecciona la cuenta del prestamo.")
        valid = false
      else
        entry[:loan_account] = account
      end

      debt_amount = entry[:amount].to_d
      debt_currency = entry[:currency].to_s

      unless debt_amount.positive? && debt_currency.present?
        @debt.errors.add(:base,
                         "Deuda #{index + 1}: el monto de la deuda debe ser mayor a cero para registrar el prestamo.")
        valid = false
        next
      end

      next if account.blank?

      if debt_currency.to_s.upcase == 'USDT' && account.currency.to_s.upcase != 'USDT'
        @debt.errors.add(:base,
                         "Deuda #{index + 1}: para deudas en USDT debes seleccionar una cuenta en USDT.")
        valid = false
        next
      end

      if debt_currency.to_s.upcase != 'USDT' && account.currency.to_s.upcase == 'USDT'
        @debt.errors.add(:base,
                         "Deuda #{index + 1}: para deudas no USDT no puedes usar cuentas en USDT.")
        valid = false
        next
      end

      loan_reference = entry[:loan_reference].to_s.gsub(/\D/, '').slice(0, 4)
      requires_loan_reference = account.account_type == 'bank_account' && account.currency.to_s.upcase == 'VES'
      if requires_loan_reference && !loan_reference.match?(/\A\d{4}\z/)
        @debt.errors.add(:base, "Deuda #{index + 1}: la referencia del prestamo debe tener 4 digitos.")
        valid = false
      end
      entry[:loan_reference] = loan_reference

      include_commission = ActiveModel::Type::Boolean.new.cast(entry[:include_commission])
      entered_commission = entry[:commission_amount].to_d.round(2)
      include_commission ||= entered_commission.positive?

      if include_commission && debt_kind.to_s == 'receivable'
        if account.account_type != 'bank_account'
          @debt.errors.add(:base, "Deuda #{index + 1}: la comision solo aplica cuando la cuenta del prestamo es bancaria.")
          valid = false
        else
          commission_amount = if entered_commission.positive?
                                entered_commission
                              else
                                calculate_account_commission_amount(amount: entry[:loan_amount], account: account)
                              end

          if commission_amount <= 0
            @debt.errors.add(:base, "Deuda #{index + 1}: la comision debe ser mayor a 0.")
            valid = false
          else
            entry[:include_commission] = true
            entry[:commission_amount] = commission_amount.round(2)
          end
        end
      else
        entry[:include_commission] = false
        entry[:commission_amount] = 0.to_d
      end

      input_amount = entry[:input_amount].to_d
      input_currency = entry[:amount_input_currency].to_s.upcase

      loan_amount = if input_amount.positive? && input_currency == account.currency.to_s.upcase
                      input_amount
                    else
                      conversion = CurrencyConverter.convert(
                        amount: debt_amount,
                        from_currency: debt_currency,
                        to_currency: account.currency,
                        on_date: entry[:issued_on] || Date.current
                      )

                      if conversion.blank? || conversion[:amount].to_d <= 0
                        @debt.errors.add(:base,
                                         "Deuda #{index + 1}: no se pudo convertir el monto de la deuda a la moneda de la cuenta seleccionada.")
                        valid = false
                        next
                      end

                      conversion[:amount].to_d
                    end

      entry[:loan_amount] = loan_amount
    end

    valid
  end

  def record_loan_disbursements(debts, entries)
    debts.zip(entries).each_with_index do |(debt, entry), index|
      existing_movements = sorted_loan_account_movements_for_debt(debt)

      unless entry[:loan_enabled]
        existing_movements.each(&:destroy!)
        remove_loan_commission_records_for_debt!(debt)
        next
      end

      account = entry[:loan_account] || current_business.accounts.where(active: true).find_by(id: entry[:loan_account_id])
      loan_amount = loan_amount_in_account_currency(entry, account)

      if account.blank? || loan_amount <= 0
        @debt.errors.add(:base, "Deuda #{index + 1}: no se pudo registrar el prestamo asociado.")
        return false
      end

      movement_attrs = {
        movement_kind: loan_movement_kind_for(debt),
        amount: loan_amount,
        description: build_loan_movement_description(debt),
        occurred_at: loan_occurred_at_for(debt),
        payment_method: account.account_type == 'bank_account' ? 'transfer' : nil,
        allow_negative_balance: true
      }
      movement_attrs[:reference] = entry[:loan_reference] if entry[:loan_reference].present?

      primary_movement = existing_movements.first

      if primary_movement.present?
        if primary_movement.account_id == account.id
          primary_movement.allow_negative_balance = true
          primary_movement.update!(movement_attrs)
          existing_movements.drop(1).each(&:destroy!)
        else
          existing_movements.each(&:destroy!)
          account.account_movements.create!(movement_attrs)
        end
      else
        account.account_movements.create!(movement_attrs)
      end

      create_loan_commission_debt_for_receivable!(debt: debt, entry: entry, account: account)
    end

    true
  rescue ActiveRecord::RecordInvalid => e
    @debt.errors.add(:base, e.message)
    false
  end

  def build_loan_movement_description(debt)
    debt_description = debt.description.to_s.strip.presence || 'Deuda sin descripcion'
    counterparty_name = debt.counterparty_display_name
    counterparty_label = debt.counterparty_label
    actor_name = Current.user&.display_name.to_s.strip.presence || 'Usuario no identificado'
    "Prestamo deuda: #{debt_description} - #{counterparty_label}: #{counterparty_name} - Registrado por: #{actor_name} [DEBT:#{debt.id}] [LOAN_DEBT]"
  end

  def loan_occurred_at_for(debt)
    now = Time.current.in_time_zone
    base_date = debt.issued_on || now.to_date

    Time.zone.local(base_date.year, base_date.month, base_date.day, now.hour, now.min, now.sec)
  end

  def current_user_can_manage_loan_debts?
    current_user_admin? || current_user_manager?
  end

  def loan_enabled_for_current_user?(raw_value)
    return false unless current_user_can_manage_loan_debts?

    ActiveModel::Type::Boolean.new.cast(raw_value)
  end

  def resolved_issued_on_for_current_user(raw_issued_on:, debt_id:)
    parsed_date = parse_debt_date(raw_issued_on)
    return parsed_date if current_user_admin?

    if debt_id.to_i.positive?
      existing_debt = current_business.debts.excluding_service_cost_records.find_by(id: debt_id)
      return existing_debt&.issued_on || Date.current
    end

    Date.current
  end

  def loan_movement_kind_for(debt)
    debt.payable? ? 'income' : 'expense'
  end

  def calculate_account_commission_amount(amount:, account:)
    percent = account.send_commission_percent.to_d.round(6) rescue 0.to_d
    min_amount = account.send_commission_min.to_d.round(2) rescue 0.to_d
    calc = amount.to_d.abs * (percent / 100)
    rounding = (account.send_commission_rounding.presence || 'superior') rescue 'superior'

    commission = case rounding.to_s
                 when 'inferior'
                   BigDecimal(((calc * 100).floor / 100.0).to_s)
                 else
                   calc.round(2, BigDecimal::ROUND_HALF_UP)
                 end

    commission = min_amount if commission < min_amount
    commission.round(2)
  end

  def create_loan_commission_debt_for_receivable!(debt:, entry:, account:)
    return unless debt.receivable?
    return unless ActiveModel::Type::Boolean.new.cast(entry[:loan_enabled])
    return unless ActiveModel::Type::Boolean.new.cast(entry[:include_commission])
    return if entry[:debt_id].to_i.positive?

    commission_amount_in_account_currency = entry[:commission_amount].to_d.round(2)
    return unless commission_amount_in_account_currency.positive?

    conversion = CurrencyConverter.convert(
      amount: commission_amount_in_account_currency,
      from_currency: account.currency,
      to_currency: debt.currency,
      on_date: debt.issued_on || Date.current
    )

    commission_amount_in_debt_currency = conversion&.dig(:amount).to_d.round(2)
    if commission_amount_in_debt_currency <= 0
      @debt.errors.add(:base, 'No se pudo convertir la comision del prestamo a la moneda de la deuda.')
      raise ActiveRecord::RecordInvalid.new(debt)
    end

    marker = loan_commission_marker_for_origin_debt(debt.id)

    linked_commission_debts = linked_loan_commission_debts_for_origin(debt)
    linked_commission_debts.each do |commission_debt|
      loan_account_movements_for_debt(commission_debt).each(&:destroy!)
      commission_debt.destroy!
    end

    commission_debt_attrs = {
      debt_kind: debt.debt_kind,
      cliente_id: debt.cliente_id,
      acreedor: debt.acreedor,
      name: "Comision del Pago #{marker}",
      description: 'Comision del Pago',
      amount: commission_amount_in_debt_currency,
      currency: debt.currency,
      issued_on: debt.issued_on || Date.current,
      due_on: debt.due_on
    }
    if Debt.column_names.include?('group_token')
      commission_debt_attrs[:group_token] = debt.group_token
    end

    commission_debt = current_business.debts.new(commission_debt_attrs)
    commission_debt.save!

    commission_reference = entry[:loan_reference].to_s.gsub(/\D/, '').slice(0, 4)

    movement_attrs = {
      movement_kind: loan_movement_kind_for(commission_debt),
      amount: commission_amount_in_account_currency,
      description: "Comision de prestamo deuda: Comision del Pago - #{commission_debt.counterparty_label}: #{commission_debt.counterparty_display_name} [DEBT:#{commission_debt.id}] [LOAN_DEBT] [LOAN_COMMISSION] #{marker}",
      occurred_at: loan_occurred_at_for(commission_debt),
      payment_method: account.account_type == 'bank_account' ? 'transfer' : nil,
      allow_negative_balance: true
    }
    movement_attrs[:reference] = commission_reference if commission_reference.present?

    account.account_movements.create!(movement_attrs)
  end

  def loan_commission_marker_for_origin_debt(debt_id)
    "[LOAN_COMMISSION_FROM_DEBT:#{debt_id}]"
  end

  def linked_loan_commission_debts_for_origin(debt)
    marker = loan_commission_marker_for_origin_debt(debt.id)
    current_business.debts.where('name LIKE ?', "%#{marker}%").to_a
  end

  def linked_loan_commission_debt_ids_for_origin(debt)
    linked_loan_commission_debts_for_origin(debt).map(&:id)
  end

  def remove_loan_commission_records_for_debt!(debt)
    linked_loan_commission_debts_for_origin(debt).each do |commission_debt|
      loan_account_movements_for_debt(commission_debt).each(&:destroy!)
      commission_debt.destroy!
    end
  end

  def remove_loan_primary_movements_for_debt!(debt)
    loan_account_movements_for_debt(debt).each(&:destroy!)
  end

  def linked_account_movements_for_debts(debts)
    movements = []

    debts.each do |debt|
      movements.concat(loan_account_movements_for_debt(debt))

      debt.debt_payments.includes(:account).each do |payment|
        movements.concat(payment_account_movements_for(payment))
      end
    end

    movements.compact.uniq { |movement| movement.id }
  end

  def reassign_deleted_debt_payments!(debts_to_delete:, grouped_debts:)
    deleted_ids = debts_to_delete.map(&:id)
    target_debts = reassignment_target_debts_for_deleted(
      debts_to_delete: debts_to_delete,
      grouped_debts: grouped_debts
    )
    return 0 if target_debts.blank?

    payments_with_context = debts_to_delete.flat_map do |debt|
      debt.debt_payments.to_a.map do |payment|
        {
          payment: payment,
          source_debt: debt,
          source_debt_kind: debt.debt_kind.to_s,
          source_currency: debt.currency.to_s.upcase
        }
      end
    end
    payments_with_context = payments_with_context
                            .uniq { |entry| entry[:payment].id }
                            .sort_by do |entry|
      payment = entry[:payment]
      [payment.occurred_at || Date.new(1970, 1, 1), payment.created_at || Time.zone.at(0), payment.id.to_i]
    end

    reassigned_count = 0

    payments_with_context.each do |entry|
      payment = entry[:payment]
      source_debt = entry[:source_debt]
      source_kind = entry[:source_debt_kind]
      source_currency = entry[:source_currency]

      target_pool = target_debts.select do |debt|
        next false if deleted_ids.include?(debt.id)

        debt.debt_kind.to_s == source_kind && debt.currency.to_s.upcase == source_currency
      end
      if source_debt.present?
        target_pool = (target_pool + explicit_group_targets_for_reassignment(
          source_debt: source_debt,
          deleted_ids: deleted_ids
        )).uniq(&:id)
      end
      target_pool = target_debts if target_pool.empty?

      target_debt = target_pool.find { |debt| debt.reload.balance.to_d > 0.01.to_d } || target_pool.first
      next if target_debt.blank?

      payment.update!(debt: target_debt)
      reassigned_count += 1
    end

    reassigned_count
  end

  def explicit_group_targets_for_reassignment(source_debt:, deleted_ids:)
    return [] if source_debt.blank?
    return [] unless source_debt.receivable?
    return [] unless cashea_group_for_show?(source_debt)

    token = debt_group_token(source_debt).to_s.strip
    return [] if token.blank?

    debts_with_effective_group_token(
      debt_kind: source_debt.debt_kind,
      token: token,
      currency: source_debt.currency,
      cliente_id: source_debt.cliente_id
    ).reject { |debt| deleted_ids.include?(debt.id) }
  end

  def reassignment_target_debts_for_deleted(debts_to_delete:, grouped_debts:)
    deleted_ids = debts_to_delete.map(&:id)
    targets = grouped_debts.reject { |debt| deleted_ids.include?(debt.id) }

    debts_to_delete.each do |debt|
      sibling_group = debts_in_same_edit_group(group_root_for(debt))
      targets.concat(sibling_group.reject { |candidate| deleted_ids.include?(candidate.id) })
    end

    sort_debts(targets.uniq(&:id))
  end

  def loan_account_movements_for_debt(debt)
    token = "[DEBT:#{debt.id}]"

    business_account_movements_scope
      .where('description ILIKE ?', "%#{token}%")
      .where(movement_kind: loan_movement_kind_for(debt))
      .where("description ILIKE :explicit_tag OR description ILIKE :legacy_prefix", explicit_tag: '%[LOAN_DEBT]%', legacy_prefix: 'Prestamo deuda:%')
      .where('description NOT ILIKE ?', '%[DP:%')
      .to_a
  end

  def sorted_loan_account_movements_for_debt(debt)
    loan_account_movements_for_debt(debt)
      .sort_by do |movement|
        [movement.occurred_at || Date.new(1970, 1, 1), movement.created_at || Time.zone.at(0),
         movement.id.to_i]
    end
      .reverse
  end

  def latest_loan_account_movement_for_debt(debt)
    sorted_loan_account_movements_for_debt(debt).first
  end

  def original_loan_account_movement_for_debt(debt)
    sorted_loan_account_movements_for_debt(debt).last
  end

  def payment_account_movements_for(payment)
    business_account_movements_scope
      .where(account_id: payment.account_id)
      .where('description ILIKE ?', "%[DP:#{payment.id}]%")
      .to_a
  end

  def principal_payment_account_movements_for(payment)
    payment_account_movements_for(payment).reject { |movement| commission_account_movement_for_payment?(movement) }
  end

  def commission_account_movement_for_payment?(movement)
    description = movement.description.to_s
    description.include?('[GASTO:') ||
      description.match?(/\bComision\s+bancaria\b/i)
  end

  def business_account_movements_scope
    AccountMovement.joins(:account).where(accounts: { business_id: current_business.id })
  end

  def loan_amount_in_account_currency(entry, account)
    return 0.to_d if account.blank?

    cached_amount = entry[:loan_amount].to_d
    return cached_amount if cached_amount.positive?

    conversion = CurrencyConverter.convert(
      amount: entry[:amount].to_d,
      from_currency: entry[:currency],
      to_currency: account.currency,
      on_date: entry[:issued_on] || Date.current
    )

    conversion&.dig(:amount).to_d
  end

  def normalize_loan_entries_to_usd!(entries)
    valid = true

    Array(entries).each_with_index do |entry, index|
      next unless entry[:loan_enabled]

      currency = entry[:currency].to_s.strip.upcase
      next unless blocked_group_currency?(currency)

      issued_on = entry[:issued_on] || Date.current
      input_amount = entry[:input_amount].to_d
      input_currency = entry[:amount_input_currency].to_s.strip.upcase

      if input_currency.blank?
        input_currency = currency
        entry[:amount_input_currency] = input_currency
      end

      # Preserve the original loan input for account movement registration.
      if input_amount <= 0
        input_amount = entry[:amount].to_d
        entry[:input_amount] = input_amount
      end

      conversion = CurrencyConverter.convert(
        amount: entry[:amount].to_d,
        from_currency: currency,
        to_currency: 'USD',
        on_date: issued_on
      )

      converted_amount = conversion&.dig(:amount).to_d
      if converted_amount <= 0
        @debt.errors.add(:base,
                         "Deuda #{index + 1}: no se pudo convertir el monto del prestamo en Bs a USD con la tasa de la fecha de emision.")
        valid = false
        next
      end

      entry[:amount] = converted_amount.round(2)
      entry[:currency] = 'USD'
    end

    valid
  end

  def parse_decimal(value)
    return 0 if value.nil?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.tr(',', '.')
    BigDecimal(cleaned)
  rescue ArgumentError
    0
  end

  def cashea_user_financing_records_for_payable_group(debts)
    payable_group_tokens = Array(debts)
                           .select { |debt| debt.payable? && debt.cashea_user_financing? }
                           .map { |debt| debt.group_token.to_s.strip }
                           .reject(&:blank?)
                           .uniq

    return [] if payable_group_tokens.empty?

    current_business.cashea_user_financings.where(payable_group_token: payable_group_tokens).to_a
  end

  def linked_receivable_debts_for_cashea_user_financing(financing_records)
    return [] if financing_records.blank?

    expected_ids = financing_records.flat_map do |record|
      Array(record.installments).filter_map do |row|
        row_hash = row.respond_to?(:to_h) ? row.to_h : {}
        (row_hash['receivable_debt_id'] || row_hash[:receivable_debt_id]).to_i
      end
    end.select(&:positive?).uniq
    return [] if expected_ids.blank?

    marker_by_id = financing_records.each_with_object({}) do |record, hash|
      hash[record.id] = true
    end

    current_business.debts.where(id: expected_ids, debt_kind: 'receivable').select do |debt|
      financing_id = debt.description.to_s[/\[CASHEA_USER_FINANCING_ID:(\d+)\]/, 1].to_i
      financing_id.positive? && marker_by_id[financing_id]
    end
  end

  def parse_payment_date(value)
    return nil if value.blank?

    raw = value.to_s.strip
    Date.strptime(raw, '%d-%m-%Y')
  rescue ArgumentError
    begin
      Date.iso8601(raw)
    rescue ArgumentError
      nil
    end
  end

  def parse_debt_date(value)
    return nil if value.blank?

    raw = value.to_s.strip
    Date.strptime(raw, '%d-%m-%Y')
  rescue ArgumentError
    begin
      Date.iso8601(raw)
    rescue ArgumentError
      nil
    end
  end

  def blocked_group_currency?(code)
    normalized = code.to_s.strip.upcase
    return true if normalized == 'VES'
    return true if normalized == 'UVI'

    normalized.include?('UNIDAD VI')
  end

  def allowed_group_currency_codes
    Account::CURRENCIES.keys
      .map { |code| code.to_s.upcase }
      .uniq
      .reject { |code| blocked_group_currency?(code) }
      .select { |code| CurrencyConverter.rate_to_ves(code).to_d.positive? }
  end

  def eligible_loan_accounts_scope
    current_business
      .accounts
      .where(active: true)
      .where.not(account_type: 'cashea')
      .where.not("REPLACE(LOWER(name), ' ', '') LIKE ?", '%payall%')
  end

  def loan_accounts_for_group_currency(group_currency)
    scope = eligible_loan_accounts_scope.ordered_by_group_and_name

    if group_currency.to_s.upcase == 'USDT'
      scope.where(currency: 'USDT')
    else
      scope.where.not(currency: 'USDT')
    end
  end

  def payment_accounts_for_group_currency(group_currency, include_inactive_fallback: false)
    base_scope = current_business.accounts
                                 .where.not(account_type: 'cashea')
                                 .where.not("REPLACE(LOWER(name), ' ', '') LIKE ?", '%payall%')

    active_scope = apply_payment_currency_filter(base_scope.where(active: true), group_currency)
    active_accounts = active_scope.ordered_by_group_and_name.to_a
    return active_accounts if active_accounts.any?

    return active_accounts unless include_inactive_fallback

    @using_inactive_payment_accounts = true
    apply_payment_currency_filter(base_scope, group_currency).ordered_by_group_and_name.to_a
  end

  def apply_payment_currency_filter(scope, group_currency)
    if group_currency.to_s.upcase == 'USDT'
      scope.where(currency: 'USDT')
    else
      scope.where(currency: %w[USD VES])
    end
  end

  def intercompany_group_payment_mode?(debts)
    debts.present? && debts.all? { |debt| intercompany_invoice_debt?(debt) }
  end

  def intercompany_invoice_debt?(debt)
    description = debt.description.to_s
    return false unless description.include?('[IC_MIRROR]')

    description.include?('[FACTURA_COMPRA:') || description.include?('[FACTURA_COMPRA_MIRROR:')
  end

  def intercompany_mirror_business_for(debts)
    return nil unless intercompany_group_payment_mode?(debts)

    mirror_businesses = debts.filter_map { |debt| debt.mirror_debt&.business }.uniq { |business| business.id }
    return nil unless mirror_businesses.size == 1

    mirror_businesses.first
  end

  def intercompany_mirror_accounts_for(business)
    return [] if business.blank?

    base_scope = business.accounts
                         .where.not(account_type: 'cashea')
                         .where.not("REPLACE(LOWER(name), ' ', '') LIKE ?", '%payall%')

    active_accounts = base_scope.where(active: true).ordered_by_group_and_name.to_a
    return active_accounts if active_accounts.any?

    @using_inactive_intercompany_mirror_accounts = true
    base_scope.ordered_by_group_and_name.to_a
  end

  def convert_entry_amounts_to_group_currency!(entries)
    valid = true

    entries.each do |entry|
      group_currency = entry[:currency].to_s.upcase
      input_currency = entry[:amount_input_currency].presence || group_currency
      amount = entry[:amount].to_d

      entry[:amount_input_currency] = input_currency
      entry[:input_amount] = amount
      next unless amount.positive?
      next if input_currency == group_currency

      conversion = CurrencyConverter.convert(
        amount: amount,
        from_currency: input_currency,
        to_currency: group_currency,
        on_date: entry[:issued_on] || Date.current
      )

      converted_amount = conversion&.dig(:amount).to_d
      unless converted_amount.positive?
        @debt.errors.add(:base,
                         "No se pudo convertir el monto desde #{input_currency} hacia #{group_currency} para registrar la deuda.")
        valid = false
        next
      end

      entry[:amount] = converted_amount.round(2)
    end

    valid
  end

  def total_usd_balance(debts)
    debts.sum do |debt|
      balance = real_balance_usd_bcv_for_debt(debt)
      balance.positive? ? balance : 0.to_d
    end.round(2)
  end

  def total_usd_amount(debts)
    debts.sum do |debt|
      amount = debt.amount.to_d
      next 0.to_d unless amount.positive? || amount.zero?

      amount_in_usd_bcv_for_debt(amount, debt)
    end.round(2)
  end

  def total_usd_paid_for_debts(debts)
    debts.sum { |debt| paid_amount_usd_bcv_for_debt(debt) }.round(2)
  end

  def total_usd_balance_for_card(debts)
    debts.sum { |debt| real_balance_usd_bcv_for_debt(debt) }.round(2)
  end

  def amount_in_usd_bcv_for_debt(amount, debt)
    value = amount.to_d
    return 0.to_d if value.zero?

    conversion = CurrencyConverter.convert(
      amount: value.abs,
      from_currency: debt.currency,
      to_currency: 'USD',
      on_date: debt_reference_date_for_usd(debt)
    )

    converted_amount = conversion&.dig(:amount).to_d
    value.negative? ? -converted_amount : converted_amount
  end

  def payment_amount_usd_bcv(payment)
    conversion = CurrencyConverter.convert(
      amount: payment.amount.to_d,
      from_currency: payment.currency,
      to_currency: 'USD',
      on_date: payment.occurred_at
    )

    conversion&.dig(:amount).to_d
  end

  def paid_amount_usd_bcv_for_debt(debt)
    payments = if debt.debt_payments.loaded?
                 debt.debt_payments
               else
                 debt.debt_payments.to_a
               end

    payments.sum { |payment| payment_amount_usd_bcv(payment) }.round(2)
  end

  def real_balance_usd_bcv_for_debt(debt)
    (amount_in_usd_bcv_for_debt(debt.amount.to_d, debt) - paid_amount_usd_bcv_for_debt(debt)).round(2)
  end

  def effective_usd_bcv_allocations_for_group(debts)
    ordered_debts = Array(debts).sort_by do |debt|
      if debt.payable?
        due_on = debt.due_on || Date.new(9999, 12, 31)
        [due_on.jd, debt.issued_on&.jd || 0, debt.created_at&.to_i || 0, debt.id.to_i]
      else
        issued_on = debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1)
        [issued_on.jd, debt.created_at&.to_i || 0, debt.id.to_i]
      end
    end

    remaining_paid = [total_usd_paid_for_debts(ordered_debts), 0.to_d].max

    ordered_debts.each_with_object({}) do |debt, allocations|
      amount = amount_in_usd_bcv_for_debt(debt.amount.to_d, debt).round(2)
      paid = [remaining_paid, amount].min.round(2)
      balance = (amount - paid).round(2)
      balance = 0.to_d if balance.abs <= 0.01.to_d

      allocations[debt.id] = { amount: amount, paid: paid, balance: balance }
      remaining_paid = (remaining_paid - paid).round(2)
    end
  end

  def effective_native_allocations_for_group(debts)
    ordered_debts = Array(debts).sort_by do |debt|
      if debt.payable?
        due_on = debt.due_on || Date.new(9999, 12, 31)
        [due_on.jd, debt.issued_on&.jd || 0, debt.created_at&.to_i || 0, debt.id.to_i]
      else
        issued_on = debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1)
        [issued_on.jd, debt.created_at&.to_i || 0, debt.id.to_i]
      end
    end

    remaining_paid = [
      ordered_debts.sum do |debt|
        payments = debt.debt_payments.loaded? ? debt.debt_payments : debt.debt_payments.to_a
        payments.sum { |payment| payment.amount_in_debt_currency.to_d }
      end,
      0.to_d,
    ].max

    ordered_debts.each_with_object({}) do |debt, allocations|
      amount = debt.amount.to_d.round(2)
      paid = [remaining_paid, amount].min.round(2)
      balance = (amount - paid).round(2)
      balance = 0.to_d if balance.abs <= 0.01.to_d

      allocations[debt.id] = { amount: amount, paid: paid, balance: balance }
      remaining_paid = (remaining_paid - paid).round(2)
    end
  end

  def cashea_group_for_show?(debt)
    return false if debt.blank?
    return false unless debt.receivable?

    debt.counterparty_display_name.to_s.strip.downcase.include?('cashea')
  end

  def parse_week_start_param(value)
    raw = value.to_s.strip
    return nil if raw.blank?

    Date.iso8601(raw).beginning_of_week(:monday)
  rescue Date::Error
    nil
  end

  def parse_group_rows_offset(value)
    parsed = value.to_i
    parsed.negative? ? 0 : parsed
  end

  def debt_week_start_for(debt)
    reference_date = debt.issued_on || debt.created_at&.to_date || Date.current
    reference_date.beginning_of_week(:monday)
  end

  def payment_week_start_for(payment)
    reference_date = payment.occurred_at || payment.created_at&.to_date || Date.current
    reference_date.beginning_of_week(:monday)
  end

  def payment_week_starts_for_scope(scope)
    scope
      .pluck(:occurred_at, :created_at)
      .map do |occurred_at, created_at|
        reference_date = occurred_at || created_at&.to_date
        reference_date&.beginning_of_week(:monday)
      end
      .compact
      .uniq
      .sort
      .reverse
  end

  def build_show_payment_rows(payments:)
    @cash_shifts_for_payment_lookup = nil
    grouped_payments_by_signature = payments.group_by do |payment|
      [payment.debt_id, payment.account_id, payment.occurred_at, payment.reference.to_s]
    end

    rows = []

    payments.each do |payment|
      shift = cash_shift_for_payment(payment)
      closed_shift = shift&.closed?
      delete_allowed = current_user_admin? || shift&.open?
      delete_block_reason = if closed_shift && !current_user_admin?
                              'Este pago pertenece a un turno ya cerrado. Solo el administrador puede eliminarlo.'
                            elsif shift.nil? && !current_user_admin?
                              'No se pudo determinar un turno abierto para este pago. Solo el administrador puede eliminarlo.'
                            end

      payment_row = {
        payment: payment,
        equivalent_usd_bcv: payment_amount_usd_bcv(payment),
        commission_amount: payment.respond_to?(:commission_amount) ? payment.commission_amount.to_d.round(2) : 0.to_d,
        debt_label: payment.excess_payment? ? 'Excedente' : (payment.debt&.description.to_s.strip.presence || 'Deuda sin descripcion'),
        delete_allowed: delete_allowed,
        delete_warning: closed_shift,
        delete_block_reason: delete_block_reason,
        is_excess: payment.excess_payment?,
      }

      unless @debt.payable?
        rows << payment_row
        next
      end

      if payment.excess_payment?
        rows << payment_row
        next
      end

      payment_movements_total = principal_payment_account_movements_for(payment).sum { |movement| movement.amount.to_d }.round(2)
      if payment_movements_total <= (payment.amount.to_d + 0.01.to_d)
        rows << payment_row
        next
      end

      signature = [payment.debt_id, payment.account_id, payment.occurred_at, payment.reference.to_s]
      has_explicit_excess_payment = grouped_payments_by_signature.fetch(signature, []).any? do |candidate|
        candidate.id != payment.id && candidate.excess_payment?
      end
      if has_explicit_excess_payment
        rows << payment_row
        next
      end

      movement_excess_amount = (payment_movements_total - payment.amount.to_d).round(2)
      if movement_excess_amount <= 0.01.to_d
        rows << payment_row
        next
      end

      movement_excess_usd_bcv = CurrencyConverter.convert(
        amount: movement_excess_amount,
        from_currency: payment.currency,
        to_currency: 'USD',
        on_date: payment.occurred_at,
      )&.dig(:amount).to_d.round(2)

      synthetic_excess_payment = DebtPayment.new(
        debt: payment.debt,
        account: payment.account,
        amount: movement_excess_amount,
        currency: payment.currency,
        payment_method: payment.payment_method,
        reference: payment.reference,
        occurred_at: payment.occurred_at,
        notes: "[VIRTUAL_OVERPAYMENT_FROM_DP:#{payment.id}]"
      )

      rows << {
        payment: synthetic_excess_payment,
        equivalent_usd_bcv: movement_excess_usd_bcv,
        commission_amount: 0.to_d,
        debt_label: 'Excedente (movimiento)',
        delete_allowed: false,
        delete_warning: false,
        delete_block_reason: 'El excedente se muestra como control con base en el movimiento real de la cuenta.',
        is_excess: true,
      }

      rows << payment_row
    end

    rows
  end

  def build_show_debt_rows(grouped_debts:, group_is_usdt:, effective_allocations:, effective_native_allocations:,
                           weekly_summary_enabled:)
    debts_for_rows = grouped_debts.sort_by do |debt|
      issued_on = debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1)
      created_at = debt.created_at || Time.zone.at(0)
      [-issued_on.jd, -created_at.to_i, -debt.id.to_i]
    end

    sale_stats_by_id = {}
    if weekly_summary_enabled
      sale_ids = debts_for_rows.filter_map { |debt| debt_source_sale_id_for_summary(debt) }.uniq
      sale_stats_by_id = sales_stats_usd_bcv_by_id(sale_ids)
    end

    financing_records_by_id = {}
    if weekly_summary_enabled
      financing_ids = debts_for_rows.filter_map { |debt| cashea_user_financing_id_for_debt(debt) }.uniq
      financing_records_by_id = current_business.cashea_user_financings.where(id: financing_ids).index_by(&:id)
    end

    debts_for_rows.map do |debt|
      loan_movement = original_loan_account_movement_for_debt(debt)
      loan_account = loan_movement&.account
      source_sale_id = debt_source_sale_id_for_summary(debt)
      source_sale_stats = sale_stats_by_id[source_sale_id] || {}
      source_sale_line = cashea_line_for_debt_and_sale(debt: debt, sale_line: source_sale_stats[:cashea_line])
      financing_id = cashea_user_financing_id_for_debt(debt)
      financing_record = financing_records_by_id[financing_id]
      financing_line_mode = financing_record&.line_mode.to_s.strip.downcase
      financing_line_mode = cashea_user_financing_line_for_debt(debt) if financing_line_mode.blank?
      is_cashea_advance_debt = cashea_advance_debt?(debt)
      cashea_advance_line_mode = cashea_advance_line_for_debt(debt)
      allocation = if group_is_usdt
                     effective_native_allocations.fetch(debt.id)
                   else
                     effective_allocations.fetch(debt.id)
                   end
      amount_for_row = allocation[:amount]
      paid_for_row = allocation[:paid]
      balance_for_row = allocation[:balance]
      row_status = if balance_for_row <= 0.01.to_d
                     'Pagada'
                   elsif paid_for_row > 0.01.to_d
                     'Parcial'
                   else
                     'Pendiente'
                   end

      {
        debt: debt,
        amount_usd_bcv: amount_for_row,
        paid_usd_bcv: paid_for_row,
        balance_usd_bcv: balance_for_row,
        source_sale_id: source_sale_id,
        source_sale_total_usd_bcv: source_sale_stats[:total_usd].to_d,
        source_sale_total_with_commission_usd_bcv: source_sale_stats[:total_with_commission_usd].to_d,
        source_sale_line: source_sale_line,
        cashea_user_financing_id: financing_id,
        cashea_user_financing_line_mode: financing_line_mode,
        cashea_user_financing_initial_ficticia_usd: financing_record&.initial_ficticia_usd.to_d,
        cashea_advance_debt: is_cashea_advance_debt,
        cashea_advance_line_mode: cashea_advance_line_mode,
        status: row_status,
        loan_enabled: loan_movement.present?,
        loan_account_id: loan_movement&.account_id,
        loan_account_name: loan_account&.name,
        loan_account_currency: loan_account&.currency,
        loan_amount: loan_movement&.amount.to_d,
        loan_reference: loan_movement&.reference.to_s.strip
      }
    end
  end

  def debt_source_sale_id_for_summary(debt)
    direct_sale_id = debt.venta_id
    return direct_sale_id.to_i if direct_sale_id.present?

    description = debt.description.to_s
    match = description.match(/\[(?:VENTA):(\d+)\]/i)
    return nil if match.blank?

    match[1].to_i
  end

  def sales_stats_usd_bcv_by_id(sale_ids)
    return {} if sale_ids.blank?

    current_business.ventas.where(id: sale_ids).each_with_object({}) do |sale, hash|
      total_usd = sale.total_usd.to_d

      if total_usd <= 0
        total_bs = sale.total_bs.to_d
        tasa = sale.tasa_dolar.to_d
        total_usd = tasa.positive? ? (total_bs / tasa).round(2) : 0.to_d
      end

      cashea_payload = sale.notes_payload['cashea_sale']
      sale_line = if cashea_payload.is_a?(Hash) && cashea_payload['enabled']
                    normalized = cashea_payload['selected_line'].to_s.strip.downcase
                    %w[cotidiana principal].include?(normalized) ? normalized : nil
                  end

      total_with_commission_usd = if cashea_payload.is_a?(Hash)
                                    cashea_payload['total_with_commission_usd'].to_d
                                  else
                                    0.to_d
                                  end

      if sale_line == 'principal' && total_with_commission_usd <= 0
        total_with_commission_usd = (total_usd * 1.05).round(2)
      end
      total_with_commission_usd = total_usd if total_with_commission_usd <= 0

      hash[sale.id] = {
        total_usd: total_usd.round(2),
        total_with_commission_usd: total_with_commission_usd.round(2),
        cashea_line: sale_line,
      }
    end
  end

  def cashea_line_for_debt_and_sale(debt:, sale_line: nil)
    normalized_sale_line = sale_line.to_s.strip.downcase
    return normalized_sale_line if %w[cotidiana principal].include?(normalized_sale_line)

    description = debt.description.to_s.downcase
    return 'principal' if description.include?('linea principal')
    return 'cotidiana' if description.include?('linea cotidiana')

    nil
  end

  def cashea_user_financing_id_for_debt(debt)
    id = debt.description.to_s[/\[CASHEA_USER_FINANCING_ID:(\d+)\]/, 1].to_i
    id.positive? ? id : nil
  end

  def cashea_user_financing_line_for_debt(debt)
    description = debt.description.to_s.downcase
    return 'principal' if description.include?('linea principal')
    return 'cotidiana' if description.include?('linea cotidiana')

    nil
  end

  def cashea_advance_debt?(debt)
    debt.description.to_s.include?('[CASHEA_ADVANCE]')
  end

  def cashea_advance_line_for_debt(debt)
    description = debt.description.to_s.downcase
    return 'principal' if description.include?('linea principal')
    return 'cotidiana' if description.include?('linea cotidiana')

    marker = debt.description.to_s[/\[LINEA:([^\]]+)\]/i, 1].to_s.strip.downcase
    return marker if %w[cotidiana principal].include?(marker)

    nil
  end

  def group_overpayment_totals(payments, total_usd_amount:)
    ordered_payments = Array(payments).sort_by do |payment|
      [
        payment.occurred_at || Date.new(1970, 1, 1),
        payment.created_at || Time.zone.at(0),
        payment.id.to_i,
      ]
    end

    remaining_usd = total_usd_amount.to_d.round(2)
    total_overpayment_usd = 0.to_d
    total_overpayment_ves = 0.to_d

    ordered_payments.each do |payment|
      payment_usd = payment_amount_usd_bcv(payment).to_d.round(2)
      next unless payment_usd.positive?

      available_before = [remaining_usd, 0.to_d].max
      overpayment_usd = [payment_usd - available_before, 0.to_d].max.round(2)

      applied_usd = [payment_usd, available_before].min.round(2)
      remaining_usd = (remaining_usd - applied_usd).round(2)

      next unless overpayment_usd.positive?

      total_overpayment_usd += overpayment_usd

      overpayment_amount_in_payment_currency = if payment_usd > 0
        (payment.amount.to_d * (overpayment_usd / payment_usd)).round(2)
      else
        0.to_d
      end

      next unless overpayment_amount_in_payment_currency.positive?

      overpayment_in_ves = CurrencyConverter.convert(
        amount: overpayment_amount_in_payment_currency,
        from_currency: payment.currency,
        to_currency: 'VES',
        on_date: payment.occurred_at,
      )&.dig(:amount).to_d

      total_overpayment_ves += overpayment_in_ves if overpayment_in_ves.positive?
    end

    {
      usd: total_overpayment_usd.round(2),
      ves: total_overpayment_ves.round(2),
    }
  end

  def debt_reference_date_for_usd(debt)
    debt.issued_on || debt.venta&.created_at&.to_date || Date.current
  end

  def debt_sort_key(debt)
    # Para deudas por pagar: primero las que tienen `due_on` (vencimiento) ordenadas
    # desde la más antigua a la más reciente; luego las que no tienen `due_on`
    # ordenadas por nombre del `acreedor` A-Z.
    if debt.payable?
      effective_due_on = if debt.respond_to?(:card_earliest_due_on) && debt.card_earliest_due_on.present?
                           debt.card_earliest_due_on
                         else
                           debt.due_on
                         end
      has_due = effective_due_on.present? ? 0 : 1
      due_key = effective_due_on.present? ? effective_due_on.to_date.jd : 0
      creditor_key = debt.acreedor.to_s.strip.downcase

      [has_due, due_key, creditor_key, debt.id.to_i]
    else
      issued_on = debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1)
      created_at = debt.created_at || Time.zone.at(0)
      normalized_name = debt.display_name.to_s.strip.downcase
      normalized_cliente = debt.counterparty_display_name.to_s.strip.downcase

      [
        -issued_on.jd,
        -created_at.to_i,
        -debt.id.to_i,
        normalized_name,
        normalized_cliente
      ]
    end
  end

  def sort_debts(debts)
    debts.sort_by { |debt| debt_sort_key(debt) }
  end

  def grouped_debt_name(base_name, root_id, grouped)
    normalized_name = base_name.to_s.strip
    normalized_name = "Deuda #{Date.current.strftime('%d-%m-%Y')}" if normalized_name.blank?
    return normalized_name unless grouped && root_id.present?

    "[GRP:#{root_id}] #{normalized_name}"
  end

  def group_root_for(debt)
    return debt if debt.group_token.present?

    root_id = debt.group_root_debt_id
    return debt if root_id.blank?

    current_business.debts.find_by(id: root_id) || debt
  end

  def debts_in_same_edit_group(debt)
    if debt.group_token.present?
      currencies = group_scope_currencies_for(currency: debt.currency, debt_kind: debt.debt_kind)

      grouped = current_business
                .debts
                .excluding_service_cost_records
                .where(debt_kind: debt.debt_kind, group_token: debt.group_token, currency: currencies)
                .includes(:venta)

      return grouped.to_a if grouped.exists?
    end

    effective_token = debt_group_token(debt).to_s.strip
    if effective_token.present?
      currencies = group_scope_currencies_for(currency: debt.currency, debt_kind: debt.debt_kind)

      grouped = current_business
                .debts
                .excluding_service_cost_records
                .where(debt_kind: debt.debt_kind, currency: currencies)
      grouped = grouped.where(cliente_id: debt.cliente_id) if debt.cliente_id.present?
      grouped = grouped.where(cliente_id: nil) if debt.cliente_id.blank?

      matched = grouped
                .includes(:venta)
                .to_a
                .select { |candidate| debt_group_token(candidate).to_s.strip == effective_token }

      return matched if matched.present?
    end

    root_id = debt.group_root_debt_id
    return [debt] if root_id.blank?

    grouped = current_business
              .debts
              .where(cliente_id: debt.cliente_id, debt_kind: debt.debt_kind)
              .includes(:venta)
              .select { |candidate| candidate.group_root_debt_id == root_id }

    grouped.presence || [debt]
  end

  def debts_for_show(debt)
    token_param = params[:group_token].to_s.strip
    if token_param.present?
      debts = debts_with_effective_group_token(
        debt_kind: debt.debt_kind,
        token: token_param,
        currency: debt.currency,
        cliente_id: debt.cliente_id,
      )
      return debts if debts.present?
    end

    if debt.group_token.present?
      debts = debts_with_effective_group_token(
        debt_kind: debt.debt_kind,
        token: debt.group_token,
        currency: debt.currency,
        cliente_id: debt.cliente_id,
      )
      return debts if debts.present?
    end

    # Sin token explicito no debemos abrir por cliente+moneda, porque mezcla ciclos legacy.
    return debts_in_same_edit_group(debt) if token_param.blank?

    return debts_in_same_edit_group(debt) unless params[:group_currency].present?

    scope = current_business
            .debts
            .excluding_service_cost_records
            .where(debt_kind: debt.debt_kind, currency: params[:group_currency].to_s.upcase)
          .includes(:venta)

    cliente_param = params[:group_cliente_id].to_s
    if cliente_param == 'none'
      scope = scope.where(cliente_id: nil)
    elsif cliente_param.present?
      scope = scope.where(cliente_id: cliente_param.to_i)
    elsif debt.cliente_id.present?
      scope = scope.where(cliente_id: debt.cliente_id)
    end

    debts = scope.to_a

    debts.presence || debts_in_same_edit_group(debt)
  end

  def collapsed_group_key(debt)
    token = debt.group_token.to_s.strip
    return "token-#{token}" if token.present?

    if debt.grouped_record? && debt.group_root_debt_id.present?
      "group-#{debt.group_root_debt_id}"
    else
      "single-#{debt.id}"
    end
  end

  def debt_group_token(debt)
    token = debt.group_token.to_s.strip
    return token if token.present?

    legacy_group_token_for(debt)
  end

  def debts_with_effective_group_token(debt_kind:, token:, currency: nil, cliente_id: nil)
    effective_token = token.to_s.strip
    return [] if effective_token.blank?

    # Fast path: modern group tokens are persisted and indexed.
    # Avoid loading and filtering large debt scopes in Ruby.
    if effective_token.start_with?('grp_')
      scope = current_business
              .debts
              .excluding_service_cost_records
              .where(debt_kind: debt_kind, group_token: effective_token)
              .includes(:venta)

      normalized_currency = currency.to_s.strip.upcase
      if normalized_currency.present?
        scope = scope.where(currency: group_scope_currencies_for(currency: normalized_currency, debt_kind: debt_kind))
      end

      if cliente_id.present?
        scope = scope.where(cliente_id: cliente_id)
      elsif !cliente_id.nil?
        scope = scope.where(cliente_id: nil)
      end

      return sort_debts(scope.to_a)
    end

    scope = current_business
            .debts
            .excluding_service_cost_records
            .where(debt_kind: debt_kind)
            .includes(:venta)

    normalized_currency = currency.to_s.strip.upcase
    if normalized_currency.present?
      scope = scope.where(currency: group_scope_currencies_for(currency: normalized_currency, debt_kind: debt_kind))
    end

    if cliente_id.present?
      scope = scope.where(cliente_id: cliente_id)
    elsif !cliente_id.nil?
      scope = scope.where(cliente_id: nil)
    end

    debts = scope.to_a.select do |candidate|
      debt_group_token(candidate).to_s.strip == effective_token
    end

    sort_debts(debts)
  end

  def redirect_after_debt_destroy(notice:, delete_group:)
    return redirect_to debts_path, notice: notice if delete_group

    show_params = {
      group_currency: params[:group_currency].presence,
      group_cliente_id: params[:group_cliente_id].presence,
      only_active: params[:only_active].presence,
      group_token: params[:group_token].presence
    }.compact

    return redirect_to debts_path, notice: notice if show_params.empty?

    group_debts = debts_for_destroy_redirect(show_params)
    if group_debts.blank?
      return redirect_to debts_path, notice: notice
    end

    group_has_pending_balance = group_debts.any? { |debt| debt.balance.to_d > 0.01.to_d }
    return redirect_to debts_path, notice: notice unless group_has_pending_balance

    next_debt = debt_for_show_redirect(show_params)
    if next_debt.present?
      redirect_to debt_path(next_debt, show_params), notice: notice
    else
      redirect_to debts_path, notice: notice
    end
  end

  def debt_refresh_url_after_destroy(show_params:, delete_group:)
    return debts_path if delete_group
    return debts_path if show_params.blank?

    group_debts = debts_for_destroy_redirect(show_params)
    return debts_path if group_debts.blank?

    group_has_pending_balance = group_debts.any? { |debt| debt.balance.to_d > 0.01.to_d }
    return debts_path unless group_has_pending_balance

    next_debt = debt_for_show_redirect(show_params)
    return debts_path if next_debt.blank?

    debt_path(next_debt, show_params)
  end

  def debt_for_show_redirect(show_params)
    token = show_params[:group_token].to_s.strip
    if token.present?
      return current_business
             .debts
             .excluding_service_cost_records
             .where(group_token: token)
             .order(created_at: :desc, id: :desc)
             .first
    end

    scope = current_business.debts.excluding_service_cost_records

    currency = show_params[:group_currency].to_s.strip.upcase
    if currency.present?
      scope = scope.where(currency: group_scope_currencies_for(currency: currency, debt_kind: @debt&.debt_kind || 'receivable'))
    end

    cliente_param = show_params[:group_cliente_id].to_s
    if cliente_param == 'none'
      scope = scope.where(cliente_id: nil)
    elsif cliente_param.present?
      scope = scope.where(cliente_id: cliente_param.to_i)
    end

    scope.order(created_at: :desc, id: :desc).first
  end

  def debts_for_destroy_redirect(show_params)
    token = show_params[:group_token].to_s.strip
    if token.present?
      return current_business
             .debts
             .excluding_service_cost_records
             .where(group_token: token)
             .to_a
    end

    scope = current_business.debts.excluding_service_cost_records

    currency = show_params[:group_currency].to_s.strip.upcase
    if currency.present?
      scope = scope.where(currency: group_scope_currencies_for(currency: currency, debt_kind: @debt&.debt_kind || 'receivable'))
    end

    cliente_param = show_params[:group_cliente_id].to_s
    if cliente_param == 'none'
      scope = scope.where(cliente_id: nil)
    elsif cliente_param.present?
      scope = scope.where(cliente_id: cliente_param.to_i)
    end

    scope.to_a
  end

  def legacy_group_token_for(debt)
    root_id = debt.group_root_debt_id
    return "legacy-#{root_id}" if root_id.present?

    "legacy-debt-#{debt.id}"
  end

  def generate_debt_group_token
    "grp_#{SecureRandom.hex(10)}"
  end

  def group_scope_currencies_for(currency:, debt_kind:)
    normalized_currency = currency.to_s.strip.upcase
    return [normalized_currency].reject(&:blank?) if normalized_currency.blank?
    return [normalized_currency] unless debt_kind.to_s == 'receivable'
    return %w[USD VES] if normalized_currency == 'USD'

    [normalized_currency]
  end

  def collapse_grouped_debts(debts)
    collapsed = debts
                .group_by { |debt| collapsed_group_key(debt) }
                .values
                .map do |grouped_debts|
                  sorted_group = sort_debts(grouped_debts)
                  root_id = sorted_group.first.group_root_debt_id

                  representative = if root_id.present?
                                     sorted_group.find { |debt| debt.id == root_id } || sorted_group.first
                                   else
                                     sorted_group.first
                                   end

                  display_currency = card_currency_for_index_group(grouped_debts).to_s.upcase

                  if display_currency == 'USD'
                    group_total_amount = total_usd_amount(grouped_debts)
                    group_total_balance = total_usd_balance_for_card(grouped_debts)
                  else
                    group_total_amount = grouped_debts.sum { |d| d.amount.to_d }.round(2)
                    group_total_balance = grouped_debts.sum { |d| d.balance.to_d }.round(2)
                  end

                  native_balance = grouped_debts
                                   .select { |item| item.currency.to_s.upcase == display_currency }
                                   .sum { |item| item.balance.to_d }
                                   .round(2)
                  grouped_count = grouped_debts.size

                  last_activity_at = group_last_activity_at_for(grouped_debts)
                  last_payment_at = group_last_payment_at_for(grouped_debts)
                  effective_allocations = effective_usd_bcv_allocations_for_group(grouped_debts)
                  pending_debts = grouped_debts.select do |debt|
                    effective_allocations.dig(debt.id, :balance).to_d > 0.01.to_d
                  end
                  overdue_debts = pending_debts.select do |debt|
                    debt.due_on.present? && debt.due_on <= Date.current
                  end
                  oldest_overdue_due_on = overdue_debts.map(&:due_on).min
                  overdue_count = overdue_debts.size
                  overdue_badges = {
                    past_due: overdue_debts.select { |debt| debt.due_on < Date.current }.group_by(&:due_on).transform_values(&:size).sort_by { |due_on, _count| due_on },
                    due_today_count: overdue_debts.count { |debt| debt.due_on == Date.current }
                  }
                  total_group_paid = grouped_debts.sum { |d| d.paid_amount.to_d }

                  earliest_due_on = pending_debts.map(&:due_on).compact.min

                  aggregated_status_label = if group_total_balance <= 0.01.to_d
                                              'Pagada'
                                            elsif overdue_count.positive?
                                              'Vencida'
                                            elsif total_group_paid > 0.01.to_d
                                              'Parcial'
                                            else
                                              'Pendiente'
                                            end

                  representative.card_currency = display_currency
                  representative.card_total_amount = group_total_amount
                  representative.card_total_balance = group_total_balance
                  representative.card_description_summary = card_description_summary_for(grouped_debts)

                  representative.define_singleton_method(:card_debts_count) { grouped_count }
                  representative.define_singleton_method(:card_native_balance) { native_balance }
                  representative.define_singleton_method(:card_last_activity_at) { last_activity_at }
                  representative.define_singleton_method(:card_last_payment_at) { last_payment_at }
                  representative.define_singleton_method(:card_oldest_overdue_due_on) { oldest_overdue_due_on }
                  representative.define_singleton_method(:card_earliest_due_on) { earliest_due_on }
                  representative.define_singleton_method(:status_label) { |_today = Date.current| aggregated_status_label }
                  representative.define_singleton_method(:card_overdue_count) { overdue_count }
                  representative.define_singleton_method(:card_overdue_counts_by_due_on) { overdue_badges[:past_due] }
                  representative.define_singleton_method(:card_due_today_count) { overdue_badges[:due_today_count] }
                  representative
                end

    sort_debts(collapsed)
  end

  def card_description_summary_for(debts)
    ordered = debts.sort_by do |debt|
      [debt.created_at || Time.zone.at(0), debt.id.to_i]
    end

    descriptions = ordered.filter_map do |debt|
      debt.description.to_s.strip.presence
    end
    missing_count = ordered.size - descriptions.size
    preview_limit = 3

    if descriptions.empty?
      return "#{format_missing_description_count(missing_count)}."
    end

    visible_descriptions = descriptions.first(preview_limit)
    hidden_description_count = [descriptions.size - visible_descriptions.size, 0].max
    hidden_total_count = hidden_description_count + [missing_count, 0].max

    return visible_descriptions.join(', ') if hidden_total_count <= 0

    "#{visible_descriptions.join(', ')} y #{format_missing_description_count(hidden_total_count)}."
  end

  def group_last_activity_at_for(debts)
    timestamps = []

    debts.each do |debt|
      timestamps << debt.updated_at if debt.updated_at.present?
      timestamps << debt.created_at if debt.created_at.present?

      payments = debt.debt_payments.loaded? ? debt.debt_payments : debt.debt_payments.to_a
      payments.each do |payment|
        timestamps << payment.updated_at if payment.updated_at.present?
        timestamps << payment.created_at if payment.created_at.present?
      end
    end

    timestamps.compact.max
  end

  def group_last_payment_at_for(debts)
    payment_dates = debts.flat_map do |debt|
      payments = debt.debt_payments.loaded? ? debt.debt_payments : debt.debt_payments.to_a
      payments.map(&:occurred_at)
    end.compact

    payment_dates.max_by { |value| sortable_time_value(value) }
  end

  def cash_shift_for_payment(payment)
    payment_date = payment.occurred_at
    return nil if payment_date.blank?

    @cash_shifts_for_payment_lookup ||= current_business.cash_shifts.order(opened_at: :desc).to_a

    @cash_shifts_for_payment_lookup.detect do |shift|
        start_date = shift.opened_at.in_time_zone('America/Caracas').to_date
        end_date = (shift.closed_at || Time.current).in_time_zone('America/Caracas').to_date
        payment_date >= start_date && payment_date <= end_date
      end
  end

  def format_missing_description_count(count)
    count.to_i == 1 ? '1 deuda sin descripcion' : "#{count.to_i} deudas sin descripcion"
  end

  def build_cliente_groups(debts, sort: :default)
    grouped = debts
              .group_by(&:cliente)
              .map { |cliente, cliente_debts| [cliente, sort_debts(cliente_debts)] }

    case sort
    when :active_overdue_then_alpha
      grouped.sort_by do |cliente, cliente_debts|
        earliest_due_on = earliest_due_on_for_group(cliente_debts)
        normalized_name = cliente&.name.to_s.strip.downcase
        if earliest_due_on.present?
          [0, earliest_due_on.jd, normalized_name]
        else
          [1, 0, normalized_name]
        end
      end
    when :cliente_name_asc
      grouped.sort_by do |cliente, _cliente_debts|
        [cliente&.name.to_s.downcase, cliente.present? ? 0 : 1]
      end
    when :paid_recent_desc
      grouped
        .map do |cliente, cliente_debts|
          ordered = cliente_debts.sort_by { |debt| paid_recency_sort_key(debt) }
          [cliente, ordered]
        end
        .sort_by do |cliente, cliente_debts|
          latest_paid_at = cliente_debts.map { |debt| debt_last_payment_at_for_index(debt) }
                                        .compact
                                        .max_by { |value| sortable_time_value(value) }
          [latest_paid_at.present? ? 0 : 1, -sortable_time_value(latest_paid_at), cliente&.name.to_s.downcase]
        end
    else
      grouped.sort_by do |cliente, cliente_debts|
        first_debt = cliente_debts.first
        first_key = first_debt ? debt_sort_key(first_debt) : [0, 0, 0, '', '']
        [first_key[0], first_key[1], cliente&.name.to_s.downcase]
      end
    end
  end

  def build_payable_groups(debts, sort: :default)
    grouped = debts
              .group_by { |debt| debt.counterparty_display_name.to_s.strip.presence || 'Sin acreedor' }
              .map { |counterparty_name, grouped_debts| [counterparty_name, sort_debts(grouped_debts)] }

    case sort
    when :active_overdue_then_alpha
      grouped.sort_by do |counterparty_name, grouped_debts|
        earliest_due_on = earliest_due_on_for_group(grouped_debts)
        normalized_name = counterparty_name.to_s.downcase
        if earliest_due_on.present?
          [0, earliest_due_on.jd, normalized_name]
        else
          [1, 0, normalized_name]
        end
      end
    else
      grouped.sort_by do |counterparty_name, grouped_debts|
        first_debt = grouped_debts.first
        first_key = first_debt ? debt_sort_key(first_debt) : [0, 0, 0, '', '']
        [first_key[0], first_key[1], counterparty_name.to_s.downcase]
      end
    end
  end

  def oldest_overdue_due_on_for_group(debts)
    today = Date.current

    Array(debts)
      .select { |debt| individual_debt_pending?(debt) }
      .map(&:due_on)
      .compact
      .select { |due_on| due_on <= today }
      .min
  end

  def earliest_due_on_for_group(debts)
    Array(debts)
      .select { |debt| debt.respond_to?(:card_total_balance) ? debt.card_total_balance.to_d > 0.01.to_d : individual_debt_pending?(debt) }
      .map do |debt|
        if debt.respond_to?(:card_earliest_due_on) && debt.card_earliest_due_on.present?
          debt.card_earliest_due_on
        else
          debt.due_on
        end
      end
      .compact
      .min
  end

  def individual_debt_pending_balance(debt)
    if debt.payable?
      real_balance_usd_bcv_for_debt(debt)
    else
      debt.balance.to_d
    end
  end

  def individual_debt_pending?(debt)
    individual_debt_pending_balance(debt) > 0.01.to_d
  end

  def overdue_count_for_group(debts)
    today = Date.current

    Array(debts).sum do |debt|
      if debt.respond_to?(:card_overdue_count)
        debt.card_overdue_count.to_i
      else
        next 0 unless individual_debt_pending?(debt)
        next 0 if debt.due_on.blank? || debt.due_on > today

        1
      end
    end
  end

  def overdue_badges_for_group(debts)
    today = Date.current
    past_due_counts = Hash.new(0)
    due_today_count = 0

    Array(debts).each do |debt|
      if debt.respond_to?(:card_overdue_counts_by_due_on)
        debt.card_overdue_counts_by_due_on.to_h.each do |due_on, count|
          next if due_on.blank?

          due_date = due_on.is_a?(Date) ? due_on : Date.parse(due_on.to_s)
          next unless due_date < today

          past_due_counts[due_date] += count.to_i
        end
        due_today_count += debt.card_due_today_count.to_i if debt.respond_to?(:card_due_today_count)
      else
        next unless balance_for_overdue_grouping(debt) > 0.01.to_d

        due_on = due_on_for_overdue_grouping(debt)
        next if due_on.blank?

        if due_on < today
          past_due_counts[due_on] += 1
        elsif due_on == today
          due_today_count += 1
        end
      end
    end

    {
      past_due: past_due_counts.sort_by { |due_on, _count| due_on },
      due_today_count: due_today_count,
    }
  end

  def balance_for_overdue_grouping(debt)
    return debt.card_total_balance.to_d if debt.respond_to?(:card_total_balance)

    debt.balance.to_d
  end

  def due_on_for_overdue_grouping(debt)
    return debt.card_oldest_overdue_due_on if debt.respond_to?(:card_oldest_overdue_due_on)

    debt.due_on
  end

  def debt_last_payment_at_for_index(debt)
    return debt.card_last_payment_at if debt.respond_to?(:card_last_payment_at) && debt.card_last_payment_at.present?

    payments = debt.debt_payments.loaded? ? debt.debt_payments : debt.debt_payments.to_a
    payments.map(&:occurred_at).compact.max
  end

  def paid_recency_sort_key(debt)
    paid_at = debt_last_payment_at_for_index(debt)
    [paid_at.present? ? 0 : 1, -sortable_time_value(paid_at), -(debt.id.to_i)]
  end

  def sortable_time_value(value)
    return 0 if value.blank?

    return value.jd if value.is_a?(Date)
    return value.to_i if value.respond_to?(:to_i)

    value.to_time.to_i
  end

  def build_group_totals(groups)
    groups.each_with_object({}) do |(cliente, debts), totals|
      debts.group_by { |debt| debt.card_currency.to_s.upcase }.each do |currency, debts_in_currency|
        normalized_currency = currency.to_s.upcase
        rate_reference = CurrencyConverter.reference_for_currency(normalized_currency)
        fallback_symbol = Account::CURRENCIES.dig(normalized_currency, :symbol) || normalized_currency

        # For USD groups we show BCV-based USD totals; for other currencies we
        # prefer the native currency symbol from Account::CURRENCIES to avoid
        # showing a '$' BCV symbol for tokens like USDT.
        if normalized_currency == 'USD'
          display_total = debts_in_currency.sum { |debt| debt.card_total_balance.to_d }.round(2)
          ves_conversion = CurrencyConverter.convert(
            amount: display_total,
            from_currency: 'USD',
            to_currency: 'VES'
          )

          totals[group_totals_key(cliente, currency)] = {
            display_total: display_total,
            display_unit: 'USD',
            display_symbol: (TasaCambio.latest_for(rate_reference)&.symbol.to_s.strip.presence || fallback_symbol),
            badge_label: "USD #{TasaCambio.latest_for(rate_reference)&.symbol.to_s.strip.presence || fallback_symbol}",
            ves_total: ves_conversion&.dig(:amount).to_d.round(2)
          }
          next
        end
        # For non-USD currencies show native totals and use native symbol.
        display_total = debts_in_currency.sum do |debt|
          if debt.respond_to?(:card_native_balance)
            debt.card_native_balance.to_d
          else
            debt.balance.to_d
          end
        end.round(2)
        ves_conversion = CurrencyConverter.convert(
          amount: display_total,
          from_currency: normalized_currency,
          to_currency: 'VES'
        )

        totals[group_totals_key(cliente, currency)] = {
          display_total: display_total,
          display_unit: normalized_currency,
          display_symbol: fallback_symbol,
          badge_label: "#{normalized_currency} #{fallback_symbol}",
          ves_total: ves_conversion&.dig(:amount).to_d.round(2)
        }
      end
    end
  end

  def prioritize_cashea_group_first(groups)
    return groups unless current_user_admin?

    cashea_groups, other_groups = Array(groups).partition do |cliente, _debts|
      cliente&.name.to_s.strip.casecmp('cashea').zero?
    end

    sorted_others = other_groups.sort_by do |cliente, _debts|
      [cliente.present? ? 0 : 1, cliente&.name.to_s.downcase]
    end

    cashea_groups + sorted_others
  end

  def cashea_banner_url_for_admin
    return nil unless current_user_admin?

    cashea_account = current_business.accounts.where(account_type: 'cashea').order(id: :desc).first
    return nil if cashea_account.blank?
    return nil unless cashea_account.payment_method_image.attached?

    helpers.url_for(cashea_account.payment_method_image)
  rescue StandardError
    nil
  end

  def group_totals_key(counterparty, currency)
    key = if counterparty.respond_to?(:id)
            counterparty&.id || 'none'
          else
            normalized = counterparty.to_s.strip
            normalized.present? ? "name:#{normalized.downcase}" : 'none'
          end

    [key, currency.to_s.upcase]
  end

  def count_debt_groups(groups)
    groups.sum do |_cliente, debts|
      debts.group_by { |debt| debt.card_currency.to_s.upcase }.size
    end
  end

  def debts_index_scope
    customer_debt_view = if instance_variable_defined?(:@customer_debt_view)
                           @customer_debt_view
                         else
                           current_user_customer_mode?
                         end
    cashea_financing_payable_only = if instance_variable_defined?(:@cashea_financing_payable_only)
                                      @cashea_financing_payable_only
                                    else
                                      cashea_financing_payable_only_filter?
                                    end

    scope = current_business
            .debts
            .excluding_service_cost_records
            .includes(:cliente, :debt_payments, :venta)

    scope = scope.where(debt_kind: 'receivable') if customer_debt_view

    if cashea_financing_payable_only
      scope = scope
              .where(debt_kind: 'payable')
              .where('debts.description ILIKE ?', '%[CASHEA_USER_FINANCING]%')
    end

    if @search_query.present?
      query = "%#{ActiveRecord::Base.sanitize_sql_like(@search_query)}%"
      scope = scope.left_outer_joins(:cliente).where('clientes.name ILIKE :q OR debts.acreedor ILIKE :q', q: query)
    end

    scope
  end

  def cashea_financing_payable_only_filter?
    ActiveModel::Type::Boolean.new.cast(params[:cashea_financing_payable_only])
  end

  def debt_balance_scope(scope, paid:)
    balance_sql = 'debts.amount - COALESCE(SUM(debt_payments.amount_in_debt_currency), 0)'
    scoped = scope.left_outer_joins(:debt_payments).select('debts.*').group('debts.id')
    paid ? scoped.having("#{balance_sql} <= 0.01") : scoped.having("#{balance_sql} > 0.01")
  end

  def paid_debt_count(scope, debt_kind:)
    debt_balance_scope(scope.where(debt_kind: debt_kind), paid: true).pluck(:id).size
  end

  def card_currency_for_index_group(grouped_debts)
    currencies = grouped_debts.map { |debt| debt.currency.to_s.upcase }.uniq
    representative = grouped_debts.first

    if representative&.receivable? && (currencies - %w[USD VES]).empty?
      return 'USD'
    end

    return currencies.first if currencies.size == 1

    representative&.currency.to_s.upcase.presence || 'USD'
  end

  def debt_pending_for_index?(debt)
    debt.card_total_balance.to_d > 0.01.to_d
  end

  def closest_due_on(debts)
    today = Date.current

    debts
      .map(&:due_on)
      .compact
      .min_by { |due_on| [(due_on - today).to_i.abs, due_on] }
  end

  def quick_cliente_params
    params.require(:cliente).permit(:name, :phone, :address, :document_type, :document_number)
  end
end
