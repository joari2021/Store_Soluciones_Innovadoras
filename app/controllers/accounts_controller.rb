class AccountsController < ApplicationController
  before_action :require_business
  before_action -> { require_module_access!(:accounts) }
  before_action :set_account, only: %i[show edit update destroy set_primary unset_primary transfer register_payment
                                       edit_movement update_movement destroy_movement
                                       edit_movement_time update_movement_time
                                       toggle_movement_verified verify_movements_by_range movement_statuses]
  before_action :set_manual_movement, only: %i[edit_movement update_movement]
  before_action :set_movement_for_time_edit, only: %i[edit_movement_time update_movement_time]
  before_action :set_movement_for_verified_toggle, only: %i[toggle_movement_verified]
  before_action :set_movement_for_destroy, only: %i[destroy_movement]
  before_action :set_bcv_rate, only: %i[index show]
  before_action :load_bank_accounts_ves, only: %i[new edit create update]
  before_action :load_cashea_categories, only: %i[new edit create update]
  before_action :load_transfer_support_data, only: %i[index show]
  before_action :ensure_accounts_management_allowed!, only: %i[new create edit update destroy set_primary unset_primary
                                                               transfer register_payment edit_movement update_movement
                                                               edit_movement_time update_movement_time
                                                               toggle_movement_verified verify_movements_by_range
                                                               destroy_movement]

  def index
    @accounts = accounts_visible_scope.with_attached_logo.ordered_by_group_and_name
    totals = accounts_visible_scope.group(:currency).sum(:balance)
    @currency_totals = Account::CURRENCIES.keys.index_with { |code| totals[code] || 0 }
  end

  def show
    @highlight_movement_id = params[:movement_id].to_i if params[:movement_id].to_i.positive?
    initialize_movement_filters

    if @account.settlement_enabled? && current_user_admin?
      AccountSettlement.sync_pending_movements_for_account!(@account)

      pending_scope = @account.account_movements.where(account_settlement_id: nil)
      pending_scope = apply_movement_date_filters(pending_scope)
      pending_scope = apply_movement_verification_filters(pending_scope)
      @pending_movements_count = pending_scope.count
      @pending_movements_total = pending_scope.sum(
        Arel.sql("CASE WHEN movement_kind = 'expense' THEN -amount ELSE amount END")
      ).to_d
      @pending_period_start = pending_scope.minimum(:occurred_at)
      @pending_period_end = pending_scope.maximum(:occurred_at)
      @account_settlements = @account.account_settlements.where(processed_at: nil)
      @account_settlements = if @account.account_type == "biopago"
          @account_settlements.order(period_start_at: :asc, closed_at: :asc)
        else
          @account_settlements.order(closed_at: :desc)
        end
      @processed_settlements_count = @account.account_settlements.where.not(processed_at: nil).count

      if @account.account_type == "biopago"
        biopago_close_info = build_biopago_pending_close_info(@account)
        @biopago_pending_day_to_close = biopago_close_info[:day]
        @biopago_pending_day_total = biopago_close_info[:total]
        @biopago_pending_day_movements_count = biopago_close_info[:movements_count]
        @biopago_can_close_pending_day = biopago_close_info[:closable]
      end

      ordered_scope = pending_scope.order(occurred_at: :desc, id: :desc)
      @pagy, @account_movements = pagy(ordered_scope, items: 100)
      @movement_query_params = build_movement_query_params
      return
    end

    ordered_scope = @account.account_movements
    ordered_scope = apply_movement_date_filters(ordered_scope)
    ordered_scope = apply_movement_verification_filters(ordered_scope)
    ordered_scope = ordered_scope.order(occurred_at: :desc, id: :desc)
    @pagy, @account_movements = pagy(ordered_scope, items: 100)
    @movement_query_params = build_movement_query_params
  end

  def new
    @account = current_business.accounts.new(account_type: "bank_account", currency: "USD", theme_color: "sky",
                                             balance: 0, active: true)
  end

  def create
    @account = current_business.accounts.new(account_params)

    if @account.save
      Account.sync_shared_fields!(@account)
      redirect_to accounts_path, notice: "Cuenta creada"
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit; end

  def update
    previous_settlement_account_id = @account.settlement_account_id

    if @account.update(account_params)
      if previous_settlement_account_id != @account.settlement_account_id
        @account.account_settlements
                .where(processed_at: nil)
                .update_all(settlement_account_id: @account.settlement_account_id, updated_at: Time.current)
      end

      Account.sync_shared_fields!(@account)
      redirect_to account_path(@account), notice: "Cuenta actualizada"
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    shared_key = @account.shared_key
    accounts_to_delete = if shared_key.present? && @account.syncable_across_businesses?
        Account.where(shared_key: shared_key)
      else
        Account.where(id: @account.id)
      end

    account_ids = accounts_to_delete.select(:id)
    Account.where(settlement_account_id: account_ids)
           .update_all(settlement_account_id: nil, updated_at: Time.current)
    AccountSettlement.where(settlement_account_id: account_ids)
                     .update_all(settlement_account_id: nil, updated_at: Time.current)

    accounts_to_delete.find_each(&:destroy)
    redirect_to accounts_path, notice: "Cuenta eliminada"
  end

  def set_primary
    unless @account.account_type == "bank_account"
      redirect_to accounts_path, alert: "Solo cuentas bancarias pueden ser principales."
      return
    end

    if @account.update(is_primary: true)
      redirect_to accounts_path, notice: "Cuenta principal actualizada."
    else
      redirect_to accounts_path, alert: @account.errors.full_messages.to_sentence
    end
  end

  def unset_primary
    unless @account.account_type == "bank_account"
      redirect_to accounts_path, alert: "Solo cuentas bancarias pueden ser principales."
      return
    end

    if @account.update(is_primary: false)
      redirect_to accounts_path, notice: "Cuenta principal removida."
    else
      redirect_to accounts_path, alert: @account.errors.full_messages.to_sentence
    end
  end

  def transfer
    redirect_path = safe_return_path(params[:return_to], fallback: accounts_path)

    if @account.account_type == "cashea"
      return redirect_to redirect_path, alert: "La cuenta Cashea no puede usarse para transferencias."
    end

    transfer_scope = params[:transfer_scope].to_s

    if transfer_scope == "other_business"
      target_business = Business.find_by(id: params[:target_business_id])
      return redirect_to redirect_path, alert: "Selecciona un negocio destino valido." if target_business.blank?

      target_account = target_business.accounts.find_by(id: params[:target_account_id])
      return redirect_to redirect_path, alert: "Selecciona una cuenta destino valida." if target_account.blank?
    else
      target_business = current_business
      target_account = current_business.accounts.find_by(id: params[:target_account_id])
      return redirect_to redirect_path, alert: "Selecciona una cuenta destino valida." if target_account.blank?
    end

    if target_account.account_type == "cashea"
      return redirect_to redirect_path, alert: "No puedes transferir hacia una cuenta Cashea."
    end

    if target_account.id == @account.id && target_business.id == current_business.id
      return redirect_to redirect_path, alert: "La cuenta destino debe ser diferente a la cuenta origen."
    end

    origin_is_cash_box = @account.account_type == "cash_box"
    allow_negative_balance = ActiveModel::Type::Boolean.new.cast(params[:allow_negative_balance])

    transfer_date = parse_transfer_date(params[:transfer_date])
    return redirect_to redirect_path, alert: "Indica una fecha valida para la transferencia." if transfer_date.blank?

    amount_from = parse_transfer_decimal(params[:amount_from])
    return redirect_to redirect_path, alert: "Indica un monto origen valido mayor a 0." unless amount_from.positive?

    transfer_payment_method = if origin_is_cash_box
        "transfer"
      else
        normalize_transfer_payment_method(params[:transfer_payment_method])
      end
    if !origin_is_cash_box && transfer_payment_method.blank?
      return redirect_to redirect_path,
                         alert: "Selecciona un metodo de pago valido para la transferencia."
    end

    reference = origin_is_cash_box ? "" : params[:reference].to_s.strip
    if !origin_is_cash_box && !valid_bank_reference?(reference)
      return redirect_to redirect_path,
                         alert: "La referencia debe tener exactamente 4 digitos."
    end

    suggested_target = suggested_transfer_amount(
      amount_from: amount_from,
      from_account: @account,
      to_account: target_account,
      transfer_date: transfer_date,
    )
    if suggested_target.blank?
      return redirect_to redirect_path,
                         alert: "No se pudo convertir el monto para la cuenta destino."
    end

    amount_to = parse_transfer_decimal(params[:amount_to])
    amount_to = suggested_target if amount_to <= 0
    return redirect_to redirect_path, alert: "Indica un monto destino valido mayor a 0." unless amount_to.positive?

    commission_amount = 0.to_d
    commission_account = nil

    if !origin_is_cash_box && transfer_commission_applicable?(transfer_payment_method)
      commission_account = Account.find_by(id: params[:commission_account_id])
      if commission_account.blank? || ![target_account.id, @account.id].include?(commission_account.id)
        return redirect_to redirect_path,
                           alert: "Selecciona cual cuenta asumira la comision de la transferencia."
      end

      if commission_account.account_type == "cashea"
        return redirect_to redirect_path,
                           alert: "La cuenta Cashea no puede usarse para comisiones de transferencia."
      end

      commission_amount = parse_transfer_decimal(params[:commission_amount])
      unless commission_amount.positive?
        commission_amount = suggested_transfer_commission_amount(
          amount_from: amount_from,
          from_account: @account,
          commission_account: commission_account,
          transfer_date: transfer_date,
        )
      end

      unless commission_amount&.positive?
        return redirect_to redirect_path,
                           alert: "No se pudo calcular la comision de la transferencia."
      end
    end

    source_required = amount_from + (commission_account&.id == @account.id ? commission_amount : 0.to_d)

    caracas_now = Time.current.in_time_zone("America/Caracas")
    occurred_at = caracas_now.change(year: transfer_date.year, month: transfer_date.month, day: transfer_date.day)

    outgoing = nil
    incoming = nil
    commission_movement = nil

    AccountMovement.transaction do
      outgoing = @account.account_movements.create!(
        movement_kind: "expense",
        amount: amount_from,
        allow_negative_balance: allow_negative_balance,
        occurred_at: occurred_at,
        payment_method: transfer_payment_method_for(@account, transfer_payment_method),
        reference: reference.presence,
        description: transfer_movement_description(base: "Transferencia a cuenta #{target_account.name} [ACCOUNT:#{target_account.id}]", reference: reference),
      )

      incoming = target_account.account_movements.create!(
        movement_kind: "income",
        amount: amount_to,
        occurred_at: occurred_at,
        payment_method: transfer_payment_method_for(target_account, transfer_payment_method),
        reference: reference.presence,
        description: transfer_movement_description(base: "Transferencia desde cuenta #{@account.name} [ACCOUNT:#{@account.id}] [AM:#{outgoing.id}]", reference: reference),
      )

      outgoing.update!(
        description: transfer_movement_description(base: "Transferencia a cuenta #{target_account.name} [ACCOUNT:#{target_account.id}] [AM:#{incoming.id}]", reference: reference),
      )

      if commission_amount.positive? && commission_account.present?
        commission_movement = commission_account.account_movements.create!(
          movement_kind: "expense",
          amount: commission_amount,
          allow_negative_balance: allow_negative_balance,
          occurred_at: occurred_at,
          payment_method: transfer_payment_method_for(commission_account, transfer_payment_method),
          reference: reference.presence,
          description: transfer_movement_description(base: "Comision de #{transfer_payment_method_label(transfer_payment_method)} por transferencia a cuenta #{target_account.name} [ACCOUNT:#{target_account.id}] [AM:#{incoming.id}]", reference: reference),
        )
      end
    end

    notice_message = "Transferencia registrada correctamente."
    respond_to do |format|
      format.html { redirect_to redirect_path, notice: notice_message }
      format.json do
        current_account_rows = [outgoing, commission_movement].compact.select { |movement| movement.account_id == @account.id }
        movement_rows_html = current_account_rows.map do |movement|
          render_to_string(
            partial: 'accounts/movement_row',
            formats: [:html],
            locals: {
              movement: movement,
              highlighted_movement: true,
              can_verify_bank_movements: (current_user_admin? && @account.account_type == 'bank_account'),
              row_number: '-',
            },
          )
        end

        account = @account.reload
        account_balance = account.balance.to_d
        bcv_equivalent_label = nil
        bcv_equivalent_value = nil
        bcv_rate = TasaCambio.latest_value("Dolar BCV")
        if account.currency == "VES" && bcv_rate.present? && bcv_rate.to_d.positive?
          usd_equivalent = account_balance / bcv_rate.to_d
          bcv_equivalent_label = helpers.format_money(usd_equivalent, unit: "$")
          bcv_equivalent_value = usd_equivalent.to_s("F")
        end

        render json: {
          success: true,
          message: notice_message,
          movement_ids: current_account_rows.map(&:id),
          movement_rows_html: movement_rows_html,
          account_balance_label: helpers.format_money(account_balance, unit: account.currency_symbol),
          account_balance_value: account_balance.to_s("F"),
          account_bcv_equivalent_label: bcv_equivalent_label,
          account_bcv_equivalent_value: bcv_equivalent_value,
        }, status: :ok
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    error_message = e.record&.errors&.full_messages&.to_sentence.presence || e.message
    respond_to do |format|
      format.html { redirect_to redirect_path, alert: error_message }
      format.json { render json: { success: false, error: error_message }, status: :unprocessable_entity }
    end
  end

  def register_payment
    allow_negative_balance = ActiveModel::Type::Boolean.new.cast(params[:allow_negative_balance])
    if Account::SPECIAL_ACCOUNT_TYPES.include?(@account.account_type)
      return respond_register_payment_error("No se pueden registrar pagos en cuentas especiales.")
    end

    concept = params[:concept].to_s.strip
    return respond_register_payment_error("Indica el concepto del pago.") if concept.blank?

    payment_date = parse_transfer_date(params[:payment_date])
    return respond_register_payment_error("Indica una fecha valida para el pago.") if payment_date.blank?

    amount = parse_transfer_decimal(params[:amount])
    return respond_register_payment_error("Indica un monto valido mayor a 0.") unless amount.positive?

    movement_kind = normalize_payment_movement_kind(params[:movement_kind])
    if movement_kind.blank?
      return respond_register_payment_error("Selecciona un tipo de movimiento valido (debito o credito).")
    end

    include_commission = ActiveModel::Type::Boolean.new.cast(params[:include_commission])
    commission_amount = include_commission ? parse_transfer_decimal(params[:commission_amount]) : 0.to_d
    if include_commission && !commission_amount.positive?
      return respond_register_payment_error("Indica un monto de comision valido mayor a 0.")
    end

    total_debit = movement_kind == "expense" ? (amount + commission_amount).round(2) : 0.to_d

    caracas_now = Time.current.in_time_zone("America/Caracas")
    occurred_at = caracas_now.change(year: payment_date.year, month: payment_date.month, day: payment_date.day)

    payment_method = @account.account_type == "bank_account" ? "transfer" : nil
    reference = params[:reference].to_s.strip

    if @account.account_type == "bank_account" && !valid_bank_reference?(reference)
      return respond_register_payment_error("La referencia debe tener exactamente 4 digitos.")
    end

    movement = nil

    AccountMovement.transaction do
      movement = @account.account_movements.create!(
        movement_kind: movement_kind,
        amount: amount,
        allow_negative_balance: allow_negative_balance,
        occurred_at: occurred_at,
        payment_method: payment_method,
        reference: reference.presence,
        description: transfer_movement_description(
          base: "#{movement_kind == "expense" ? "Pago" : "Credito manual"}: #{concept}",
          reference: reference,
        ),
      )

      if include_commission && commission_amount.positive?
        @account.account_movements.create!(
          movement_kind: "expense",
          amount: commission_amount,
          allow_negative_balance: allow_negative_balance,
          occurred_at: occurred_at,
          payment_method: payment_method,
          reference: reference.presence,
          description: transfer_movement_description(base: "Comision de pago: #{concept}", reference: reference),
        )
      end
    end

    notice_message = movement_kind == "expense" ? "Pago registrado correctamente." : "Credito registrado correctamente."
    respond_to do |format|
      format.html { redirect_to account_path(@account, movement_id: movement.id), notice: notice_message }
      format.json do
        row_html = render_to_string(
          partial: 'accounts/movement_row',
          formats: [:html],
          locals: {
            movement: movement,
            highlighted_movement: true,
            can_verify_bank_movements: (current_user_admin? && @account.account_type == 'bank_account'),
          },
        )

        render json: {
          success: true,
          message: notice_message,
          movement_id: movement.id,
          movement_row_html: row_html,
          account_balance: @account.reload.balance.to_d.to_f,
          account_balance_label: helpers.format_money(@account.balance, unit: @account.currency_symbol),
        }
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    respond_register_payment_error(e.record&.errors&.full_messages&.to_sentence.presence || e.message)
  end

  def edit_movement
    @movement_concept = movement_concept_from_description(@movement.description)
    @movement_date = @movement.occurred_at&.in_time_zone("America/Caracas")&.to_date
  end

  def update_movement
    if transfer_main_movement?(@movement)
      return update_transfer_movement
    end

    concept = params[:concept].to_s.strip
    return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                       alert: "Indica el concepto del movimiento." if concept.blank?

    payment_date = parse_transfer_date(params[:payment_date])
    if payment_date.blank?
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "Indica una fecha valida para el movimiento."
    end

    amount = parse_transfer_decimal(params[:amount])
    unless amount.positive?
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "Indica un monto valido mayor a 0."
    end

    movement_kind = normalize_payment_movement_kind(params[:movement_kind])
    if movement_kind.blank?
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "Selecciona un tipo de movimiento valido (debito o credito)."
    end

    reference = params[:reference].to_s.strip
    if @account.account_type == "bank_account" && !valid_bank_reference?(reference)
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "La referencia debe tener exactamente 4 digitos."
    end

    caracas_now = Time.current.in_time_zone("America/Caracas")
    occurred_at = caracas_now.change(year: payment_date.year, month: payment_date.month, day: payment_date.day)
    payment_method = @account.account_type == "bank_account" ? "transfer" : nil

    @movement.update!(
      movement_kind: movement_kind,
      amount: amount,
      occurred_at: occurred_at,
      payment_method: payment_method,
      reference: reference.presence,
      description: transfer_movement_description(
        base: "#{movement_kind == "expense" ? "Pago" : "Credito manual"}: #{concept}",
        reference: reference,
      ),
    )

    redirect_to account_path(@account, movement_id: @movement.id), notice: "Movimiento manual actualizado correctamente."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                alert: e.record&.errors&.full_messages&.to_sentence.presence || e.message
  end

  def edit_movement_time
    movement_time = @movement.occurred_at&.in_time_zone("America/Caracas") ||
                    @movement.created_at&.in_time_zone("America/Caracas") ||
                    Time.current.in_time_zone("America/Caracas")
    @movement_date = movement_time.to_date
    @movement_time_value = movement_time.strftime("%H:%M")
  end

  def update_movement_time
    movement_date = parse_transfer_date(params[:movement_date])
    if movement_date.blank?
      if request.format.json?
        return render json: { error: "Indica una fecha valida en formato dd-mm-aaaa." }, status: :unprocessable_entity
      end

      return redirect_to edit_movement_time_account_path(@account, movement_id: @movement.id),
                         alert: "Indica una fecha valida en formato dd-mm-aaaa."
    end

    time_parts = parse_time_only(params[:movement_time])
    if time_parts.blank?
      if request.format.json?
        return render json: { error: "Indica una hora valida en formato HH:MM." }, status: :unprocessable_entity
      end

      return redirect_to edit_movement_time_account_path(@account, movement_id: @movement.id),
                         alert: "Indica una hora valida en formato HH:MM."
    end

    raw_reference = params[:movement_reference].to_s.strip
    updated_reference = raw_reference.presence
    raw_amount = params[:movement_amount]
    updated_amount = @movement.amount.to_d
    if raw_amount.present?
      parsed_amount = parse_transfer_decimal(raw_amount)
      unless parsed_amount.positive?
        error_message = "Indica un monto valido mayor a 0."
        if request.format.json?
          return render json: { error: error_message }, status: :unprocessable_entity
        end

        return redirect_to edit_movement_time_account_path(@account, movement_id: @movement.id),
                           alert: error_message
      end
      updated_amount = parsed_amount.round(2)
    end

    if @account.account_type == "bank_account" && updated_reference.present? && !valid_bank_reference?(updated_reference)
      error_message = "La referencia debe tener exactamente 4 digitos."
      if request.format.json?
        return render json: { error: error_message }, status: :unprocessable_entity
      end

      return redirect_to edit_movement_time_account_path(@account, movement_id: @movement.id),
                         alert: error_message
    end

    base_time = @movement.occurred_at&.in_time_zone("America/Caracas") ||
                @movement.created_at&.in_time_zone("America/Caracas") ||
                Time.current.in_time_zone("America/Caracas")
    updated_occurred_at = base_time.change(
      year: movement_date.year,
      month: movement_date.month,
      day: movement_date.day,
      hour: time_parts[0],
      min: time_parts[1],
      sec: 0,
    )

    updated_targets = movement_time_update_targets(@movement)

    AccountMovement.transaction do
      updated_targets.each do |row|
        row.update!(
          occurred_at: updated_occurred_at,
          reference: updated_reference,
          amount: updated_amount,
        )
        sync_sale_payment_from_account_movement!(
          movement: row,
          updated_amount: updated_amount,
          updated_reference: updated_reference,
          updated_occurred_at: updated_occurred_at,
        )
      end
    end

    if request.format.json?
      signed_amount = @movement.movement_kind == "expense" ? -updated_amount : updated_amount
      signed_label = "#{signed_amount.negative? ? "-" : "+"}#{helpers.format_money(signed_amount.abs, unit: @account.currency_symbol)}"
      return render json: {
                      updated_ids: updated_targets.map(&:id),
                      occurred_at_iso: updated_occurred_at.in_time_zone("America/Caracas").iso8601,
                      occurred_at_label: movement_occurred_at_label(updated_occurred_at),
                      occurred_at_date_value: updated_occurred_at.in_time_zone("America/Caracas").strftime("%d-%m-%Y"),
                      occurred_at_time_value: updated_occurred_at.in_time_zone("America/Caracas").strftime("%H:%M"),
                      reference_label: updated_reference.presence || "-",
                      reference_digits: updated_reference.to_s.gsub(/\D/, ""),
                      amount_label: signed_label,
                      amount_digits: format("%.2f", signed_amount.abs.to_d).gsub(/\D/, ""),
                    }, status: :ok
    end

    redirect_to account_path(@account, movement_id: @movement.id),
                notice: "Fecha, hora, referencia y monto del movimiento actualizados correctamente."
  rescue ActiveRecord::RecordInvalid => e
    if request.format.json?
      return render json: { error: e.record&.errors&.full_messages&.to_sentence.presence || e.message }, status: :unprocessable_entity
    end

    redirect_to edit_movement_time_account_path(@account, movement_id: @movement.id),
                alert: e.record&.errors&.full_messages&.to_sentence.presence || e.message
  end

  def toggle_movement_verified
    unless bank_account_verification_enabled?
      return render json: { error: "Esta accion solo esta disponible para cuentas bancarias." }, status: :forbidden
    end

    requested_verified = if params.key?(:verified)
                           ActiveModel::Type::Boolean.new.cast(params[:verified])
                         else
                           !@movement.verified?
                         end

    @movement.update!(
      verified: requested_verified,
      verified_source: requested_verified ? "manual" : nil,
    )

    render json: {
      id: @movement.id,
      verified: @movement.verified?,
      verified_label: @movement.verified? ? "Verificado" : "No verificado",
      verified_source: @movement.verified_source,
    }, status: :ok
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record&.errors&.full_messages&.to_sentence.presence || e.message }, status: :unprocessable_entity
  end

  def movement_statuses
    movement_ids = Array(params[:ids]).map(&:to_i).select(&:positive?).uniq
    latest_movement_id = @account.account_movements.maximum(:id).to_i
    scope_signature = nil
    account = @account.reload
    account_balance = account.balance.to_d
    account_balance_label = helpers.format_money(account_balance, unit: account.currency_symbol)
    account_balance_value = account_balance.to_s("F")
    bcv_rate = TasaCambio.latest_value("Dolar BCV")
    bcv_equivalent_label = nil
    bcv_equivalent_value = nil

    if account.currency == "VES" && bcv_rate.present? && bcv_rate.to_d.positive?
      usd_equivalent = account_balance / bcv_rate.to_d
      bcv_equivalent_label = helpers.format_money(usd_equivalent, unit: "$")
      bcv_equivalent_value = usd_equivalent.to_s("F")
    end

    scope_sync_requested = ActiveModel::Type::Boolean.new.cast(params[:scope_sync])
    if scope_sync_requested
      filtered_scope = @account.account_movements

      from_date = parse_filter_date(params[:fecha_desde])
      to_date = parse_filter_date(params[:fecha_hasta])
      if from_date.present? && to_date.present? && from_date > to_date
        from_date, to_date = to_date, from_date
      end

      if from_date.present?
        filtered_scope = filtered_scope.where("occurred_at >= ?", from_date.in_time_zone("America/Caracas").beginning_of_day)
      end

      if to_date.present?
        filtered_scope = filtered_scope.where("occurred_at <= ?", to_date.in_time_zone("America/Caracas").end_of_day)
      end

      verified_filter = normalize_verified_filter(params[:verificado])
      if @account.account_type == "bank_account"
        case verified_filter
        when "verified"
          filtered_scope = filtered_scope.where(verified: true)
        when "unverified"
          filtered_scope = filtered_scope.where(verified: false)
        end
      end

      current_page = params[:page].to_i
      current_page = 1 if current_page < 1
      per_page = params[:items].to_i
      per_page = 100 if per_page < 1
      per_page = [per_page, 200].min

      ordered_scope = filtered_scope.order(occurred_at: :desc, id: :desc)
      page_rows = ordered_scope
                  .offset((current_page - 1) * per_page)
                  .limit(per_page)
                  .pluck(:id, :updated_at)

      scope_count = filtered_scope.count
      scope_max_id = filtered_scope.maximum(:id).to_i
      scope_max_updated_at = filtered_scope.maximum(:updated_at)&.utc&.iso8601(6).to_s
      page_signature = page_rows.map { |id, updated_at| "#{id}:#{updated_at&.utc&.iso8601(6)}" }.join(",")
      scope_signature_payload = [scope_count, scope_max_id, scope_max_updated_at, current_page, per_page, page_signature].join("|")
      scope_signature = Digest::SHA256.hexdigest(scope_signature_payload)
    end

    if movement_ids.blank?
      return render json: {
               success: true,
               rows: {},
               latest_movement_id: latest_movement_id,
               scope_signature: scope_signature,
               account_balance_label: account_balance_label,
               account_balance_value: account_balance_value,
               account_bcv_equivalent_label: bcv_equivalent_label,
               account_bcv_equivalent_value: bcv_equivalent_value,
             }, status: :ok
    end

    rows = @account.account_movements.where(id: movement_ids).each_with_object({}) do |movement, hash|
      reference_value = movement.reference.to_s.strip

      hash[movement.id] = {
        verified: movement.respond_to?(:verified) && movement.verified?,
        verified_source: movement.respond_to?(:verified_source) ? movement.verified_source.to_s : "",
        occurred_at_iso: movement.occurred_at.in_time_zone("America/Caracas").iso8601,
        occurred_at_label: movement_occurred_at_label(movement.occurred_at),
        reference_label: reference_value.presence || "-",
        reference_digits: reference_value.gsub(/\D/, ""),
      }
    end

    render json: {
      success: true,
      rows: rows,
      latest_movement_id: latest_movement_id,
      scope_signature: scope_signature,
      account_balance_label: account_balance_label,
      account_balance_value: account_balance_value,
      account_bcv_equivalent_label: bcv_equivalent_label,
      account_bcv_equivalent_value: bcv_equivalent_value,
    }, status: :ok
  end

  def verify_movements_by_range
    unless bank_account_verification_enabled?
      return render json: { error: "Esta accion solo esta disponible para cuentas bancarias." }, status: :forbidden
    end

    from_date = parse_filter_date(params[:fecha_desde])
    to_date = parse_filter_date(params[:fecha_hasta])
    if from_date.blank? || to_date.blank?
      return render json: { error: "Debes seleccionar el rango completo de fechas." }, status: :unprocessable_entity
    end

    if from_date > to_date
      from_date, to_date = to_date, from_date
    end

    scope = @account.account_movements.where(
      occurred_at: from_date.in_time_zone("America/Caracas").beginning_of_day..to_date.in_time_zone("America/Caracas").end_of_day,
    )

    requested_verified = ActiveModel::Type::Boolean.new.cast(params.fetch(:verified, true))

    updated_count = if requested_verified
      scope.where(verified: false).update_all(
        verified: true,
        verified_source: "manual",
        updated_at: Time.current,
      )
    else
      scope.where(verified: true).update_all(
        verified: false,
        verified_source: nil,
        updated_at: Time.current,
      )
    end

    render json: {
      updated_count: updated_count,
      requested_verified: requested_verified,
      from: from_date.strftime("%d-%m-%Y"),
      to: to_date.strftime("%d-%m-%Y"),
    }, status: :ok
  end

  def destroy_movement
    movement_id = @movement.id

    if transfer_main_movement?(@movement)
      destroy_transfer_movement_cluster!(@movement)
    else
      @movement.destroy!
    end

    respond_to do |format|
      format.html do
        redirect_to account_path(@account), notice: "Movimiento ##{movement_id} eliminado correctamente."
      end
      format.json do
        render json: {
          success: true,
          movement_id: movement_id,
          message: "Movimiento ##{movement_id} eliminado correctamente.",
        }, status: :ok
      end
    end
  rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordInvalid => e
    message = e.message.presence || "No se pudo eliminar el movimiento."

    respond_to do |format|
      format.html do
        redirect_to account_path(@account), alert: message
      end
      format.json do
        render json: { success: false, error: message }, status: :unprocessable_entity
      end
    end
  end

  private

  def initialize_movement_filters
    @selected_fecha_desde = parse_filter_date(params[:fecha_desde])
    @selected_fecha_hasta = parse_filter_date(params[:fecha_hasta])
    @selected_verificado = normalize_verified_filter(params[:verificado])

    if @selected_fecha_desde.present? && @selected_fecha_hasta.present? && @selected_fecha_desde > @selected_fecha_hasta
      @selected_fecha_desde, @selected_fecha_hasta = @selected_fecha_hasta, @selected_fecha_desde
    end

    @selected_fecha_desde_value = normalized_filter_date_value(params[:fecha_desde], @selected_fecha_desde)
    @selected_fecha_hasta_value = normalized_filter_date_value(params[:fecha_hasta], @selected_fecha_hasta)
    @movement_filters_applied = [
      params[:fecha_desde].to_s.strip,
      params[:fecha_hasta].to_s.strip,
      (@selected_verificado == "all" ? "" : @selected_verificado),
    ].any?(&:present?)
  end

  def apply_movement_date_filters(scope)
    filtered_scope = scope

    if @selected_fecha_desde.present?
      filtered_scope = filtered_scope.where("occurred_at >= ?",
                                            @selected_fecha_desde.in_time_zone("America/Caracas").beginning_of_day)
    end

    if @selected_fecha_hasta.present?
      filtered_scope = filtered_scope.where("occurred_at <= ?",
                                            @selected_fecha_hasta.in_time_zone("America/Caracas").end_of_day)
    end

    filtered_scope
  end

  def apply_movement_verification_filters(scope)
    return scope unless scope.respond_to?(:where)
    return scope unless @account.account_type == "bank_account"

    case @selected_verificado
    when "verified"
      scope.where(verified: true)
    when "unverified"
      scope.where(verified: false)
    else
      scope
    end
  end

  def parse_filter_date(raw_value)
    return nil if raw_value.blank?

    normalized = raw_value.to_s.strip
    return Date.strptime(normalized.tr("/", "-"), "%d-%m-%Y") if normalized.match?(%r{\A\d{1,2}[/-]\d{1,2}[/-]\d{4}\z})
    return Date.iso8601(normalized) if normalized.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.parse(normalized)
  rescue ArgumentError
    nil
  end

  def normalized_filter_date_value(raw_value, parsed_value)
    return parsed_value.strftime("%d-%m-%Y") if parsed_value.present?

    raw_value.to_s.strip
  end

  def build_movement_query_params
    {}.tap do |hash|
      hash[:fecha_desde] = @selected_fecha_desde_value if @selected_fecha_desde_value.present?
      hash[:fecha_hasta] = @selected_fecha_hasta_value if @selected_fecha_hasta_value.present?
      hash[:verificado] = @selected_verificado if @selected_verificado.present? && @selected_verificado != "all"
    end
  end

  def normalize_verified_filter(raw_value)
    value = raw_value.to_s.strip.downcase
    return "verified" if value == "verified"
    return "unverified" if value == "unverified"

    "all"
  end

  def parse_transfer_date(raw_value)
    return nil if raw_value.blank?

    normalized = raw_value.to_s.strip
    return Date.strptime(normalized.tr("/", "-"), "%d-%m-%Y") if normalized.match?(%r{\A\d{1,2}[/-]\d{1,2}[/-]\d{4}\z})
    return Date.iso8601(normalized) if normalized.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.parse(normalized)
  rescue ArgumentError
    nil
  end

  def parse_transfer_decimal(value)
    return 0.to_d if value.blank?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.gsub(/\s/, "").gsub(/[^\d.,-]/, "")
    normalized = if cleaned.include?(",")
        cleaned.gsub(".", "").gsub(",", ".")
      else
        cleaned
      end

    BigDecimal(normalized)
  rescue ArgumentError
    0.to_d
  end

  def safe_return_path(raw_value, fallback:)
    raw = raw_value.to_s.strip
    return fallback if raw.blank?
    return fallback unless raw.start_with?("/")
    return fallback if raw.start_with?("//")

    raw
  end

  def normalize_payment_movement_kind(raw_value)
    value = raw_value.to_s.strip.downcase
    return "expense" if value == "expense"
    return "income" if value == "income"

    nil
  end

  def suggested_transfer_amount(amount_from:, from_account:, to_account:, transfer_date:)
    return amount_from.to_d.round(2) if from_account.currency == to_account.currency

    from_rate = transfer_rate_to_ves(currency: from_account.currency, transfer_date: transfer_date)
    to_rate = transfer_rate_to_ves(currency: to_account.currency, transfer_date: transfer_date)
    return nil unless from_rate.positive? && to_rate.positive?

    (amount_from.to_d * from_rate / to_rate).round(2)
  end

  def transfer_rate_to_ves(currency:, transfer_date:)
    code = currency.to_s.upcase
    return 1.to_d if code == "VES"

    on_date = %w[USD EUR].include?(code) ? transfer_date : nil
    CurrencyConverter.rate_to_ves(code, on_date: on_date).to_d
  end

  def normalize_transfer_payment_method(value)
    normalized = value.to_s.strip
    return normalized if %w[third_party_transfer interbank_transfer mobile_payment].include?(normalized)

    nil
  end

  def valid_bank_reference?(value)
    value.to_s.match?(/\A\d{4}\z/)
  end

  def transfer_movement_description(base:, reference: nil)
    base
  end

  def transfer_commission_applicable?(payment_method)
    %w[interbank_transfer mobile_payment].include?(payment_method.to_s)
  end

  def calculated_transfer_commission(amount_from, from_account:)
    account = from_account
    return 0.to_d if account.blank?

    percent = account.send_commission_percent.to_d
    minimum = account.send_commission_min.to_d
    rounding = account.send_commission_rounding.to_s.presence || "superior"

    raw_commission = amount_from.to_d * (percent / 100)
    cents = if rounding == "inferior"
        (raw_commission * 100).floor
      else
        (raw_commission * 100).round
      end

    rounded_commission = (BigDecimal(cents.to_s) / 100).round(2)
    [rounded_commission, minimum].max.round(2)
  end

  def suggested_transfer_commission_amount(amount_from:, from_account:, commission_account:, transfer_date:)
    base_commission = calculated_transfer_commission(amount_from, from_account: from_account)
    return base_commission if commission_account.blank?
    return base_commission if from_account.currency == commission_account.currency

    from_rate = transfer_rate_to_ves(currency: from_account.currency, transfer_date: transfer_date)
    to_rate = transfer_rate_to_ves(currency: commission_account.currency, transfer_date: transfer_date)
    return nil unless from_rate.positive? && to_rate.positive?

    (base_commission * from_rate / to_rate).round(2)
  end

  def transfer_payment_method_label(payment_method)
    AccountMovement::PAYMENT_METHODS[payment_method.to_s] || payment_method.to_s.humanize
  end

  def transfer_payment_method_for(account, payment_method)
    account.account_type == "bank_account" ? payment_method : nil
  end

  def set_manual_movement
    @movement = @account.account_movements.find_by(id: params[:movement_id])
    return if @movement.present? && editable_account_movement?(@movement)

    redirect_to account_path(@account), alert: "Solo puedes editar o eliminar movimientos manuales."
  end

  def set_movement_for_destroy
    @movement = @account.account_movements.find_by(id: params[:movement_id])
    return if @movement.present?

    respond_to do |format|
      format.html do
        redirect_to account_path(@account), alert: "No se encontro el movimiento seleccionado."
      end
      format.json do
        render json: { success: false, error: "No se encontro el movimiento seleccionado." }, status: :not_found
      end
    end
  end

  def set_movement_for_time_edit
    @movement = @account.account_movements.find_by(id: params[:movement_id])
    return if @movement.present?

    redirect_to account_path(@account), alert: "No se encontro el movimiento seleccionado."
  end

  def set_movement_for_verified_toggle
    @movement = @account.account_movements.find_by(id: params[:movement_id])
    return if @movement.present?

    render json: { error: "No se encontro el movimiento seleccionado." }, status: :not_found
  end

  def bank_account_verification_enabled?
    @account.account_type == "bank_account"
  end

  def manual_account_movement_editable?(movement)
    return false unless current_user_admin?
    return false if movement.blank?
    return false if movement.account_settlement_id.present? || movement.cambio_efectivo_id.present?

    return true if transfer_main_movement?(movement)

    description = movement.description.to_s
    !description.match?(/\[(?:DEBT|DP|VENTA|VENTA_DRAFT|FACTURA_COMPRA|PURCHASE_INVOICE|GASTO|ACCOUNT|AM|CASH_SHIFT|CAMBIO_EFECTIVO):\d+\]/i)
  end

  def editable_account_movement?(movement)
    manual_account_movement_editable?(movement) || transfer_main_movement?(movement)
  end

  def update_transfer_movement
    payment_date = parse_transfer_date(params[:payment_date])
    if payment_date.blank?
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "Indica una fecha valida para el movimiento."
    end

    amount = parse_transfer_decimal(params[:amount])
    unless amount.positive?
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "Indica un monto valido mayor a 0."
    end

    reference = params[:reference].to_s.strip
    if (@account.account_type == "bank_account" || transfer_counterpart_for(@movement)&.account_type == "bank_account") && !valid_bank_reference?(reference)
      return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                         alert: "La referencia debe tener exactamente 4 digitos."
    end

    counterpart = transfer_counterpart_for(@movement)
    return redirect_to account_path(@account), alert: "No se encontro el movimiento espejo de la transferencia." if counterpart.blank?

    caracas_now = Time.current.in_time_zone("America/Caracas")
    occurred_at = caracas_now.change(year: payment_date.year, month: payment_date.month, day: payment_date.day)

    counterpart_amount = suggested_transfer_amount(
      amount_from: amount,
      from_account: @account,
      to_account: counterpart.account,
      transfer_date: payment_date,
    )
    return redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                       alert: "No se pudo recalcular el monto en la cuenta relacionada." if counterpart_amount.blank? || counterpart_amount <= 0

    AccountMovement.transaction do
      update_transfer_side_movement!(@movement, amount: amount, occurred_at: occurred_at, reference: reference, counterpart: counterpart)
      update_transfer_side_movement!(counterpart, amount: counterpart_amount, occurred_at: occurred_at, reference: reference, counterpart: @movement)
      outgoing_amount = @movement.movement_kind == "expense" ? amount : counterpart_amount
      sync_transfer_commission_for_update!(@movement, counterpart, amount: outgoing_amount, occurred_at: occurred_at, reference: reference, payment_date: payment_date)
    end

    redirect_to account_path(@account, movement_id: @movement.id), notice: "Transferencia actualizada correctamente."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to edit_movement_account_path(@account, movement_id: @movement.id),
                alert: e.record&.errors&.full_messages&.to_sentence.presence || e.message
  end

  def update_transfer_side_movement!(movement, amount:, occurred_at:, reference:, counterpart:)
    movement.update!(
      amount: amount,
      occurred_at: occurred_at,
      payment_method: transfer_payment_method_for(movement.account, "transfer"),
      reference: reference.presence,
      description: transfer_side_description_for(movement: movement, counterpart: counterpart, reference: reference),
    )
  end

  def transfer_side_description_for(movement:, counterpart:, reference:)
    base = if movement.movement_kind == "expense"
        "Transferencia a cuenta #{counterpart.account.name} [ACCOUNT:#{counterpart.account_id}] [AM:#{counterpart.id}]"
      else
        "Transferencia desde cuenta #{counterpart.account.name} [ACCOUNT:#{counterpart.account_id}] [AM:#{counterpart.id}]"
      end
    transfer_movement_description(base: base, reference: reference)
  end

  def sync_transfer_commission_for_update!(movement, counterpart, amount:, occurred_at:, reference:, payment_date:)
    incoming = movement.movement_kind == "income" ? movement : counterpart
    outgoing = movement.movement_kind == "expense" ? movement : counterpart
    commission = transfer_commission_for_incoming(incoming)
    return if commission.blank?

    recalculated_commission = suggested_transfer_commission_amount(
      amount_from: amount,
      from_account: outgoing.account,
      commission_account: commission.account,
      transfer_date: payment_date,
    )
    return if recalculated_commission.blank? || recalculated_commission <= 0

    commission.update!(
      amount: recalculated_commission,
      occurred_at: occurred_at,
      payment_method: transfer_payment_method_for(commission.account, "transfer"),
      reference: reference.presence,
      description: transfer_movement_description(
        base: "Comision de transferencia a cuenta #{incoming.account.name} [ACCOUNT:#{incoming.account_id}] [AM:#{incoming.id}]",
        reference: reference,
      ),
    )
  end

  def destroy_transfer_movement_cluster!(movement)
    counterpart = transfer_counterpart_for(movement)
    incoming = movement.movement_kind == "income" ? movement : counterpart
    incoming ||= counterpart if counterpart&.movement_kind == "income"

    ids = [movement&.id, counterpart&.id]
    if incoming.present?
      ids.concat(transfer_commissions_for_incoming(incoming).pluck(:id))
    end

    AccountMovement.where(id: ids.compact.uniq).find_each(&:destroy!)
  end

  def transfer_counterpart_for(movement)
    related_id = extract_movement_source_id(movement.description, "AM")
    return nil if related_id.blank?

    movement_scope_for_business.find_by(id: related_id)
  end

  def transfer_commission_for_incoming(incoming_movement)
    transfer_commissions_for_incoming(incoming_movement).order(created_at: :desc).first
  end

  def transfer_commissions_for_incoming(incoming_movement)
    movement_scope_for_business
      .where(movement_kind: "expense")
      .where("description ILIKE ?", "%Comision%transferencia%")
      .where("description LIKE ?", "%[AM:#{incoming_movement.id}]%")
  end

  def movement_time_update_targets(movement)
    return [movement] unless transfer_main_movement?(movement)

    counterpart = transfer_counterpart_for(movement)
    incoming = movement.movement_kind == "income" ? movement : counterpart
    incoming ||= counterpart if counterpart&.movement_kind == "income"
    commissions = incoming.present? ? transfer_commissions_for_incoming(incoming).to_a : []

    [movement, counterpart, *commissions].compact.uniq
  end

  def transfer_main_movement?(movement)
    return false if movement.blank?

    description = movement.description.to_s
    return false unless description.match?(/\[AM:\d+\]/)
    return false unless description.match?(/\[ACCOUNT:\d+\]/)

    description.match?(/\ATransferencia\s+/i)
  end

  def parse_time_only(raw_value)
    match = raw_value.to_s.strip.match(/\A([01]?\d|2[0-3]):([0-5]\d)\z/)
    return nil if match.blank?

    [match[1].to_i, match[2].to_i]
  end

  def sync_sale_payment_from_account_movement!(movement:, updated_amount:, updated_reference:, updated_occurred_at:)
    sale_sync_context = sale_payment_sync_context_for_movement(movement)
    return if sale_sync_context.blank?

    sale = current_business.ventas.find_by(id: sale_sync_context[:sale_id])
    return if sale.blank?

    target_payment = find_sale_payment_for_movement_sync(
      sale: sale,
      movement: movement,
      payment_kind: sale_sync_context[:payment_kind],
      updated_reference: updated_reference,
      updated_occurred_at: updated_occurred_at,
      updated_amount: updated_amount,
    )
    return if target_payment.blank?

    payment_method = target_payment.payment_method.to_s
    next_reference = updated_reference
    if %w[transfer mobile].include?(payment_method) && next_reference.blank?
      next_reference = target_payment.reference.to_s.strip
    end

    amount_original = updated_amount.to_d.round(2)
    rate = sale.tasa_dolar.to_d
    amount_usd = if target_payment.currency.to_s == "VES"
      rate.positive? ? (amount_original / rate).round(2) : 0.to_d
    else
      amount_original
    end

    target_payment.update!(
      amount_original: amount_original,
      amount_usd: amount_usd,
      payment_date: updated_occurred_at.in_time_zone("America/Caracas").to_date,
      reference: next_reference.presence,
    )
  end

  def sale_payment_sync_context_for_movement(movement)
    description = movement.description.to_s
    sale_id_match = description.match(/\[VENTA:(\d+)\]/)
    return nil if sale_id_match.blank?

    payment_kind = if description.match?(/\AIngreso\s+venta\s+#\d+/i)
      "in"
    elsif description.match?(/\AVuelto\s+venta\s+#\d+/i)
      "out"
    else
      nil
    end
    return nil if payment_kind.blank?

    {
      sale_id: sale_id_match[1].to_i,
      payment_kind: payment_kind,
    }
  end

  def find_sale_payment_for_movement_sync(sale:, movement:, payment_kind:, updated_reference:, updated_occurred_at:, updated_amount:)
    scope = sale.venta_payments.where(account_id: movement.account_id, payment_kind: payment_kind)
    normalized_method = sale_payment_method_from_movement(movement.payment_method)
    scope = scope.where(payment_method: normalized_method) if normalized_method.present?

    target_date = updated_occurred_at.in_time_zone("America/Caracas").to_date
    reference = updated_reference.to_s.strip

    if reference.present?
      by_reference = scope.where(reference: reference).order(updated_at: :desc, id: :desc).first
      return by_reference if by_reference.present?
    end

    by_date = scope.where(payment_date: target_date)
    return by_date.first if by_date.count == 1

    if by_date.exists?
      exact_amount = by_date.where(amount_original: updated_amount.to_d.round(2)).order(updated_at: :desc, id: :desc).first
      return exact_amount if exact_amount.present?
    end

    candidates = scope.order(updated_at: :desc, id: :desc).to_a
    return candidates.first if candidates.size == 1

    nil
  end

  def sale_payment_method_from_movement(account_movement_method)
    case account_movement_method.to_s
    when "mobile_payment"
      "mobile"
    when "transfer"
      "transfer"
    else
      nil
    end
  end

  def movement_occurred_at_label(value)
    movement_time = value.in_time_zone("America/Caracas")
    l(movement_time.in_time_zone("Caracas"), format: :short)
  rescue StandardError
    movement_time.strftime("%d/%m/%Y %H:%M")
  end

  def movement_scope_for_business
    AccountMovement.joins(:account).where(accounts: { business_id: current_business.id })
  end

  def extract_movement_source_id(description, tag)
    match = description.to_s.match(/\[#{Regexp.escape(tag)}:(\d+)\]/i)
    match&.captures&.first&.to_i
  end

  def movement_concept_from_description(description)
    text = description.to_s.strip
    text = text.gsub(/\s*-\s*Ref\s+[^\s\]]+/i, "").strip
    text = text.sub(/\A(?:Pago|Credito\s+manual):\s*/i, "").strip
    text.presence || "Movimiento manual"
  end

  def set_account
    @account = accounts_visible_scope.find(params[:id])
  end

  def load_transfer_support_data
    return @transfer_accounts_payload = [] unless current_user_admin?

    @transfer_accounts_payload = current_business.accounts
      .where(active: true)
      .where.not(account_type: "cashea")
      .ordered_by_group_and_name
      .map do |account|
      group_label = Account.group_label_for_type(account.account_type)
      {
        id: account.id,
        name: account.name,
        display_name: account.name_with_cash_role,
        currency: account.currency,
        symbol: account.currency_symbol,
        balance: account.balance.to_d.to_f,
        account_type: account.account_type,
        send_commission_percent: account.send_commission_percent.to_d.to_f,
        send_commission_min: account.send_commission_min.to_d.to_f,
        send_commission_rounding: account.send_commission_rounding.to_s.presence || "superior",
        group_label: group_label,
        group_rank: Account::ACCOUNT_GROUP_LABELS.index(group_label) || 99,
      }
    end

    @transfer_latest_rates = Account::CURRENCIES.keys.each_with_object({}) do |currency, hash|
      hash[currency] = CurrencyConverter.rate_to_ves(currency, on_date: nil).to_d.to_f
    end
    @transfer_latest_rates["VES"] = 1.0
    # Lista de negocios y sus cuentas (para transferencias a otros negocios)
    @transfer_businesses_payload = Business.order(:name).map do |b|
      next if b.id == current_business.id

      accounts = b.accounts
                  .where(active: true)
                  .where.not(account_type: "cashea")
                  .ordered_by_group_and_name
                  .map do |account|
        {
                      id: account.id,
                      name: account.name,
                      display_name: account.name_with_cash_role,
                      currency: account.currency,
                      symbol: account.currency_symbol,
                      balance: account.balance.to_d.to_f,
                      account_type: account.account_type,
                      send_commission_percent: account.send_commission_percent.to_d.to_f,
                      send_commission_min: account.send_commission_min.to_d.to_f,
                      send_commission_rounding: account.send_commission_rounding.to_s.presence || "superior",
                      group_label: Account.group_label_for_type(account.account_type),
                      group_rank: Account::ACCOUNT_GROUP_LABELS.index(Account.group_label_for_type(account.account_type)) || 99,
                    }
      end

      {
        id: b.id,
        name: b.respond_to?(:nombre) ? b.nombre : (b.name || "Negocio #{b.id}"),
        accounts: accounts,
      }
    end.compact
  end

  def ensure_accounts_management_allowed!
    return if current_user_admin?

    deny_access("Solo el administrador puede gestionar cuentas o registrar movimientos.")
  end

  def accounts_visible_scope
    scope = current_business.accounts
    return scope if current_user_admin?
    return scope.none unless current_user_manager?

    scope.where(
      "accounts.account_type IN (:types) OR LOWER(accounts.name) LIKE :payall",
      types: Account::SPECIAL_ACCOUNT_TYPES + ["cash_box"],
      payall: "%payall%",
    )
  end

  def account_params
    params.require(:account).permit(
      :name,
      :account_type,
      :currency,
      :balance,
      :cash_role,
      :cashea_line_mode,
      :cashea_cotidiana_installments,
      :cashea_min_purchase_usd,
      :cashea_principal_min_purchase_usd,
      :cashea_commission_percent,
      :send_commission_percent,
      :send_commission_min,
      :send_commission_rounding,
      :receive_commission_percent,
      :receive_commission_min,
      :receive_commission_rounding,
      :cashea_allow_pos,
      :cashea_allow_biopago,
      *1.upto(6).map { |level| "cashea_level_#{level}_initial_percent".to_sym },
      *1.upto(6).map { |level| "cashea_principal_level_#{level}_initial_percent".to_sym },
      :theme_color,
      :active,
      :settlement_account_id,
      :notes,
      :logo,
      :small_logo,
      :payment_method_image,
      cashea_cotidiana_category_ids: [],
    )
  end

  def set_bcv_rate
    @bcv_rate = TasaCambio.latest_value("Dolar BCV")
    @usdt_rate = TasaCambio.latest_value("USDT") || TasaCambio.latest_value("USDT Bybit")
  end

  def load_bank_accounts_ves
    @bank_accounts_ves = current_business.accounts
                                         .where(account_type: "bank_account", currency: "VES")
                                         .ordered_by_group_and_name
  end

  def load_cashea_categories
    @cashea_categories = current_business.categorias.order(:nombre)
  end

  def respond_register_payment_error(message)
    respond_to do |format|
      format.html { redirect_to account_path(@account), alert: message }
      format.json { render json: { success: false, error: message }, status: :unprocessable_entity }
    end
  end

  def build_biopago_pending_close_info(account)
    return default_biopago_close_info unless account&.account_type == "biopago"

    oldest_pending_settlement = account.account_settlements
                                       .where(processed_at: nil)
                                       .order(period_start_at: :asc, closed_at: :asc, id: :asc)
                                       .first

    if oldest_pending_settlement.present?
      period_start = oldest_pending_settlement.period_start_at || oldest_pending_settlement.closed_at
      period_day = period_start&.in_time_zone("America/Caracas")&.to_date

      return {
               day: period_day,
               total: oldest_pending_settlement.total_amount.to_d.round(2),
               movements_count: oldest_pending_settlement.movements_count,
               closable: oldest_pending_settlement.total_amount.to_d.positive?,
             }
    end

    today_start = closure_reference_day_start_caracas

    pending_before_today = account.account_movements
                                  .where(account_settlement_id: nil)
                                  .where("occurred_at < ?", today_start)

    oldest_movement = pending_before_today.to_a.min_by do |movement|
      occurred_at_caracas = movement.occurred_at&.in_time_zone("America/Caracas")
      [occurred_at_caracas&.to_date, occurred_at_caracas, movement.id]
    end
    return default_biopago_close_info if oldest_movement.blank?

    oldest_day = oldest_movement.occurred_at.in_time_zone("America/Caracas").to_date
    day_start = oldest_day.in_time_zone("America/Caracas").beginning_of_day
    day_end = oldest_day.in_time_zone("America/Caracas").end_of_day

    day_scope = account.account_movements
                       .where(account_settlement_id: nil)
                       .where(occurred_at: day_start..day_end)

    day_total = day_scope.sum(
      Arel.sql("CASE WHEN movement_kind = 'expense' THEN -amount ELSE amount END")
    ).to_d.round(2)

    {
      day: oldest_day,
      total: day_total,
      movements_count: day_scope.count,
      closable: day_total.positive?,
    }
  end

  def default_biopago_close_info
    {
      day: nil,
      total: 0.to_d,
      movements_count: 0,
      closable: false,
    }
  end
end
