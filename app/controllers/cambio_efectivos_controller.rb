class CambioEfectivosController < ApplicationController
  before_action :require_business
  before_action -> { require_module_access!(:ventas) }
  before_action :ensure_can_manage_cash_exchange!, only: %i[create validate]
  before_action :ensure_can_manage_cashea_advance!, only: %i[cashea_advance]
  before_action :set_cambio_efectivo, only: %i[destroy]
  before_action :authorize_destroy!, only: %i[destroy]

  def index
    initialize_date_filters
    scope = current_business.cambio_efectivos.includes(:user, :cash_shift).order(occurred_at: :desc)
    @cambio_efectivos = apply_date_filters(scope)
  end

  def create
    payload = cambio_efectivo_params
    delivery_option = normalize_delivery_option(payload[:delivery_option], payload[:delivery_target])
    delivery_target = delivery_target_from_option(delivery_option)

    open_cash_shift = current_business.cash_shifts.open.first
    if open_cash_shift.blank?
      return render json: { error: "Debes abrir un turno antes de registrar la pasarela de cambios." },
                    status: :unprocessable_entity
    end

    efectivo_vendido = parse_decimal(payload[:efectivo_vendido], default: 0).round(2)
    monto_caja_operativa = parse_decimal(payload[:monto_caja_operativa], default: 0).round(2)
    monto_caja_deposito = parse_decimal(payload[:monto_caja_deposito], default: 0).round(2)
    monto_recibido = parse_decimal(payload[:monto_recibido], default: 0).round(2)
    monto_cuenta_origen = parse_decimal(payload[:monto_cuenta_origen], default: 0).round(2)
    recargo_percent = parse_decimal(payload[:recargo_percent], default: 0).round(2)
    payment_group = payload[:payment_group].to_s

    if efectivo_vendido <= 0
      return render json: { error: "Debes indicar el efectivo a vender." }, status: :unprocessable_entity
    end

    if monto_recibido <= 0
      return render json: { error: "Debes indicar el monto a cobrar." }, status: :unprocessable_entity
    end

    if delivery_target == 'cash' && (monto_caja_operativa + monto_caja_deposito - efectivo_vendido).abs > 0.01
      return render json: { error: "Los montos de caja no cuadran con el efectivo a vender." },
                    status: :unprocessable_entity
    end

    cash_box_account = current_business.accounts.find_by(
      account_type: "cash_box",
      cash_role: "cash_box",
      currency: "VES",
    )
    cash_deposit_account = current_business.accounts.find_by(
      account_type: "cash_box",
      cash_role: "cash_deposit",
      currency: "VES",
    )
    primary_bank_account = current_business.accounts.find_by(
      account_type: "bank_account",
      currency: "VES",
      is_primary: true,
    )

    if delivery_target == 'cash'
      if cash_box_account.blank? || cash_deposit_account.blank?
        return render json: { error: "No se encontraron las cajas en Bs configuradas." },
                      status: :unprocessable_entity
      end
    else
      if primary_bank_account.blank?
        return render json: { error: "No existe una cuenta bancaria principal en Bs para enviar fondos." },
                      status: :unprocessable_entity
      end

      if (monto_cuenta_origen - efectivo_vendido).abs > 0.01
        return render json: { error: "El monto a enviar debe coincidir con el descuento en la cuenta origen." },
                      status: :unprocessable_entity
      end
    end

    allowed_payment_group = payment_group_allowed_for_delivery_target?(payment_group: payment_group,
                                                                      delivery_target: delivery_target)
    unless allowed_payment_group
      return render json: { error: "Metodo de pago no valido." }, status: :unprocessable_entity
    end

    payments = Array(payload[:payments])
    payment_rows = []
    total_paid = 0.to_d

    payments.each do |payment|
      amount = parse_decimal(payment[:amount], default: 0).round(2)
      next unless amount.positive?

      account = current_business.accounts.find_by(id: payment[:account_id])
      return render json: { error: "Cuenta de pago no encontrada." }, status: :unprocessable_entity if account.nil?

      if account.currency.to_s != "VES"
        return render json: { error: "Solo se permiten pagos en Bs para la pasarela de cambios." },
                      status: :unprocessable_entity
      end

      unless payment_account_allowed?(account: account, payment_group: payment_group, delivery_target: delivery_target)
        return render json: { error: "La cuenta seleccionada no es valida para el metodo de pago elegido." },
                      status: :unprocessable_entity
      end

      method = payment_method_for_account(account: account, payment_group: payment_group, raw_method: payment[:method])
      if account.account_type == "bank_account" && payment_group == "bank"
        unless %w[transfer mobile].include?(method)
          return render json: { error: "Selecciona transferencia o pago movil." }, status: :unprocessable_entity
        end

        reference = payment[:reference].to_s.strip
        unless reference.match?(/^\d{4}$/)
          return render json: { error: "La referencia debe tener 4 digitos." }, status: :unprocessable_entity
        end

        payment_date = parse_payment_date(payment[:payment_date])
        if payment_date.blank?
          return render json: { error: "Debes indicar la fecha del pago." }, status: :unprocessable_entity
        end
      end

      payment_rows << {
        account: account,
        amount: amount,
        method: method,
        reference: payment[:reference].to_s.strip,
        payment_date: payment[:payment_date].to_s,
      }

      total_paid += amount
    end

    if payment_rows.empty?
      return render json: { error: "Debes registrar al menos un metodo de pago." }, status: :unprocessable_entity
    end

    if total_paid + 0.01 < monto_recibido
      return render json: { error: "El total cobrado no puede ser menor al monto a cobrar." },
                    status: :unprocessable_entity
    end

    payment_details = payment_rows.map do |row|
      {
        account_id: row[:account].id,
        account_name: row[:account].name_with_cash_role,
        account_type: row[:account].account_type,
        amount: row[:amount].to_d.to_f,
        method: row[:method],
        reference: row[:reference],
        payment_date: row[:payment_date],
      }
    end

    cambio_efectivo = current_business.cambio_efectivos.new(
      user: Current.user,
      cash_shift: open_cash_shift,
      efectivo_vendido: efectivo_vendido,
      monto_caja_operativa: monto_caja_operativa,
      monto_caja_deposito: monto_caja_deposito,
      monto_recibido: monto_recibido,
      recargo_percent: recargo_percent,
      payment_group: payment_group,
      currency: "VES",
      payment_details: {
        delivery_target: delivery_target,
        delivery_option: delivery_option,
        source_account_id: primary_bank_account&.id,
        source_account_name: primary_bank_account&.name_with_cash_role,
        source_amount: monto_cuenta_origen.to_d.to_f,
        payments: payment_details,
      },
      occurred_at: Time.current,
    )

    begin
      CambioEfectivo.transaction do
        cambio_efectivo.save!

        if delivery_target == 'cash' && monto_caja_operativa.positive?
          cash_box_account.account_movements.create!(
            cambio_efectivo: cambio_efectivo,
            movement_kind: "expense",
            amount: monto_caja_operativa,
            description: "Retiro de caja por pasarela de cambios [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
            occurred_at: Time.current,
          )
        end

        if delivery_target == 'cash' && monto_caja_deposito.positive?
          cash_deposit_account.account_movements.create!(
            cambio_efectivo: cambio_efectivo,
            movement_kind: "expense",
            amount: monto_caja_deposito,
            description: "Retiro de deposito por pasarela de cambios [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
            occurred_at: Time.current,
          )
        end

        if delivery_target == 'digital' && monto_cuenta_origen.positive? && primary_bank_account.present?
          source_payment_method = delivery_option == 'third_party_bancamiga' ? 'third_party_transfer' : 'mobile_payment'

          primary_bank_account.account_movements.create!(
            cambio_efectivo: cambio_efectivo,
            movement_kind: "expense",
            amount: monto_cuenta_origen,
            description: "Salida por pasarela de cambios [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
            payment_method: source_payment_method,
            occurred_at: Time.current,
          )

          if delivery_option_requires_mobile_commission?(delivery_option)
            commission_amount = (monto_cuenta_origen.to_d * 0.003).round(2)
            if commission_amount.positive?
              primary_bank_account.account_movements.create!(
                cambio_efectivo: cambio_efectivo,
                movement_kind: "expense",
                amount: commission_amount,
                description: "Comision pago movil pasarela [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
                payment_method: "mobile_payment",
                occurred_at: Time.current,
              )
            end
          end
        end

        payment_rows.each do |row|
          movement_attrs = {
            cambio_efectivo: cambio_efectivo,
            movement_kind: "income",
            amount: row[:amount],
            description: "Ingreso por pasarela de cambios [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
            occurred_at: Time.current,
          }

          if row[:account].account_type == "bank_account" && %w[transfer mobile].include?(row[:method])
            movement_attrs[:payment_method] = row[:method] == "mobile" ? "mobile_payment" : "transfer"
          end

          movement_attrs[:reference] = row[:reference].presence if row[:reference].present?

          row[:account].account_movements.create!(movement_attrs)
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      return render json: { error: e.message }, status: :unprocessable_entity
    end

    render json: {
      id: cambio_efectivo.id,
      message: "Pasarela de cambios registrada correctamente.",
    }, status: :created
  end

  def validate
    payload = cambio_efectivo_params
    delivery_option = normalize_delivery_option(payload[:delivery_option], payload[:delivery_target])
    delivery_target = delivery_target_from_option(delivery_option)

    open_cash_shift = current_business.cash_shifts.open.first
    if open_cash_shift.blank?
      return render json: { error: "Debes abrir un turno antes de registrar la pasarela de cambios." },
                    status: :unprocessable_entity
    end

    efectivo_vendido = parse_decimal(payload[:efectivo_vendido], default: 0).round(2)
    monto_caja_operativa = parse_decimal(payload[:monto_caja_operativa], default: 0).round(2)
    monto_caja_deposito = parse_decimal(payload[:monto_caja_deposito], default: 0).round(2)
    monto_recibido = parse_decimal(payload[:monto_recibido], default: 0).round(2)
    monto_cuenta_origen = parse_decimal(payload[:monto_cuenta_origen], default: 0).round(2)
    payment_group = payload[:payment_group].to_s

    if efectivo_vendido <= 0
      return render json: { error: "Debes indicar el efectivo a vender." }, status: :unprocessable_entity
    end

    if monto_recibido <= 0
      return render json: { error: "Debes indicar el monto a cobrar." }, status: :unprocessable_entity
    end

    if delivery_target == 'cash' && (monto_caja_operativa + monto_caja_deposito - efectivo_vendido).abs > 0.01
      return render json: { error: "Los montos de caja no cuadran con el efectivo a vender." },
                    status: :unprocessable_entity
    end

    cash_box_account = current_business.accounts.find_by(
      account_type: "cash_box",
      cash_role: "cash_box",
      currency: "VES",
    )
    cash_deposit_account = current_business.accounts.find_by(
      account_type: "cash_box",
      cash_role: "cash_deposit",
      currency: "VES",
    )

    if delivery_target == 'cash'
      if cash_box_account.blank? || cash_deposit_account.blank?
        return render json: { error: "No se encontraron las cajas en Bs configuradas." },
                      status: :unprocessable_entity
      end
    else
      primary_bank_account = current_business.accounts.find_by(
        account_type: "bank_account",
        currency: "VES",
        is_primary: true,
      )

      if primary_bank_account.blank?
        return render json: { error: "No existe una cuenta bancaria principal en Bs para enviar fondos." },
                      status: :unprocessable_entity
      end

      if (monto_cuenta_origen - efectivo_vendido).abs > 0.01
        return render json: { error: "El monto a enviar debe coincidir con el descuento en la cuenta origen." },
                      status: :unprocessable_entity
      end
    end

    unless payment_group_allowed_for_delivery_target?(payment_group: payment_group, delivery_target: delivery_target)
      return render json: { error: "Metodo de pago no valido." }, status: :unprocessable_entity
    end

    render json: { success: true }
  end

  def cashea_advance
    payload = cashea_advance_params
    open_cash_shift = current_business.cash_shifts.open.first
    if open_cash_shift.blank?
      return render json: { error: "Debes abrir un turno antes de registrar el avance Cashea." },
                    status: :unprocessable_entity
    end

    cashea_payload = payload[:cashea] || {}
    payout_payload = payload[:payout] || {}
    payments_payload = Array(payload[:payments])

    monto_entrega_bs = parse_decimal(payload[:monto_entrega_bs], default: 0).round(2)
    comision_percent = parse_decimal(payload[:comision_percent], default: 0).round(2)
    monto_cobro_bs = parse_decimal(payload[:monto_cobro_bs], default: 0).round(2)
    payout_date = parse_payment_date(payout_payload[:payment_date])

    if monto_entrega_bs <= 0
      return render json: { error: "Debes indicar el monto a entregar." }, status: :unprocessable_entity
    end

    if comision_percent.negative?
      return render json: { error: "El porcentaje de comision no puede ser negativo." }, status: :unprocessable_entity
    end

    expected_cobro_bs = (monto_entrega_bs + ((monto_entrega_bs * comision_percent) / 100)).round(2)
    if (monto_cobro_bs - expected_cobro_bs).abs > 0.01
      return render json: { error: "El monto a cobrar no coincide con el monto + comision configurada." }, status: :unprocessable_entity
    end

    if payout_date.blank?
      return render json: { error: "Debes indicar la fecha del pago de salida." }, status: :unprocessable_entity
    end

    bcv_rate = TasaCambio.find_by(description: "Dolar BCV", fecha_referencia: payout_date)&.valor.to_d
    if bcv_rate <= 0
      return render json: { error: "No hay tasa BCV registrada para la fecha de salida seleccionada." }, status: :unprocessable_entity
    end

    monto_cobro_usd = (monto_cobro_bs.to_d / bcv_rate).round(2)
    if monto_cobro_usd <= 15.to_d
      return render json: { error: "El monto total a cobrar debe superar $15 para continuar con avance Cashea." }, status: :unprocessable_entity
    end

    cashea_account = current_business.accounts.find_by(id: cashea_payload[:account_id], account_type: "cashea", active: true)
    if cashea_account.blank?
      return render json: { error: "No se encontro una cuenta Cashea activa para procesar el avance." }, status: :unprocessable_entity
    end

    selected_line = cashea_payload[:selected_line].to_s.strip.downcase
    unless %w[cotidiana principal].include?(selected_line)
      return render json: { error: "Debes seleccionar una linea Cashea valida." }, status: :unprocessable_entity
    end

    if selected_line == "cotidiana" && !cashea_account.cashea_supports_cotidiana?
      return render json: { error: "La cuenta Cashea no permite linea cotidiana." }, status: :unprocessable_entity
    end

    if selected_line == "principal" && !cashea_account.cashea_supports_principal?
      return render json: { error: "La cuenta Cashea no permite linea principal." }, status: :unprocessable_entity
    end

    min_usd = selected_line == "principal" ? cashea_account.cashea_principal_min_purchase_usd.to_d : cashea_account.cashea_min_purchase_usd.to_d
    if min_usd.positive? && monto_cobro_usd < min_usd
      return render json: { error: "El monto total del avance no alcanza el minimo requerido para la linea Cashea seleccionada." },
                    status: :unprocessable_entity
    end

    initial_usd = parse_decimal(cashea_payload[:initial_usd], default: 0).round(2)
    if initial_usd.negative?
      return render json: { error: "El monto inicial Cashea no puede ser negativo." }, status: :unprocessable_entity
    end

    if initial_usd > monto_cobro_usd
      return render json: { error: "El monto inicial no puede superar el total del avance." }, status: :unprocessable_entity
    end

    financed_usd = (monto_cobro_usd - initial_usd).round(2)
    installments = normalize_cashea_installments(Array(cashea_payload[:installments]))

    if financed_usd.positive? && installments.blank?
      return render json: { error: "Debes configurar las cuotas Cashea para el saldo financiado." }, status: :unprocessable_entity
    end

    installments_total = installments.sum { |row| row[:amount_usd].to_d }.round(2)
    if financed_usd.positive? && (installments_total - financed_usd).abs > 0.01
      return render json: { error: "La suma de cuotas debe ser igual al saldo financiado Cashea." }, status: :unprocessable_entity
    end

    payout_account = current_business.accounts.find_by(id: payout_payload[:account_id], active: true, currency: "VES")
    if payout_account.blank?
      return render json: { error: "Debes seleccionar una cuenta valida para la entrega del avance." }, status: :unprocessable_entity
    end

    unless %w[cash_box bank_account].include?(payout_account.account_type.to_s)
      return render json: { error: "La cuenta de entrega debe ser caja o bancaria." }, status: :unprocessable_entity
    end

    payout_amount = parse_decimal(payout_payload[:amount], default: 0).round(2)
    if payout_amount <= 0 || (payout_amount - monto_entrega_bs).abs > 0.01
      return render json: { error: "El monto de salida debe coincidir con el monto a entregar al cliente." }, status: :unprocessable_entity
    end

    payout_reference = payout_payload[:reference].to_s.strip
    include_commission = ActiveModel::Type::Boolean.new.cast(payout_payload[:include_commission])

    if payout_account.account_type == "bank_account" && !payout_reference.match?(/^\d{4}$/)
      return render json: { error: "La referencia bancaria de salida debe tener 4 digitos." }, status: :unprocessable_entity
    end

    if include_commission && payout_account.account_type != "bank_account"
      return render json: { error: "La comision de salida solo aplica para pagos desde cuentas bancarias." }, status: :unprocessable_entity
    end

    payout_commission_amount = include_commission ? calculated_transfer_commission(payout_amount, from_account: payout_account) : 0.to_d
    payment_rows = []
    total_paid = 0.to_d
    payments_payload.each do |payment|
      amount = parse_decimal(payment[:amount], default: 0).round(2)
      next unless amount.positive?

      account = current_business.accounts.find_by(id: payment[:account_id])
      return render json: { error: "Cuenta de cobro no encontrada." }, status: :unprocessable_entity if account.blank?

      if account.currency.to_s != "VES" || account.account_type.to_s == "cashea"
        return render json: { error: "Solo se permiten cuentas de cobro en Bs distintas de Cashea." }, status: :unprocessable_entity
      end

      method = payment_method_for_incoming_payment(account, payment[:method])
      reference = payment[:reference].to_s.strip
      payment_date = parse_payment_date(payment[:payment_date])
      if payment_date.blank?
        return render json: { error: "Debes indicar la fecha de cada cobro." }, status: :unprocessable_entity
      end

      if account.account_type == "bank_account" && !reference.match?(/^\d{4}$/)
        return render json: { error: "La referencia bancaria de cobro debe tener 4 digitos." }, status: :unprocessable_entity
      end

      payment_rows << {
        account: account,
        amount: amount,
        method: method,
        reference: reference,
        payment_date: payment_date,
      }
      total_paid += amount
    end

    cashea_zero_initial = initial_usd <= 0.to_d

    if payment_rows.empty? && !cashea_zero_initial
      return render json: { error: "Debes registrar al menos un metodo de cobro." }, status: :unprocessable_entity
    end

    if !cashea_zero_initial && total_paid + 0.01 < monto_cobro_bs
      return render json: { error: "El total cobrado no puede ser menor al monto total del avance." }, status: :unprocessable_entity
    end

    monto_caja_operativa = payout_account.account_type == "cash_box" && payout_account.cash_role == "cash_box" ? payout_amount : 0.to_d
    monto_caja_deposito = payout_account.account_type == "cash_box" && payout_account.cash_role == "cash_deposit" ? payout_amount : 0.to_d

    cambio_efectivo = current_business.cambio_efectivos.new(
      user: Current.user,
      cash_shift: open_cash_shift,
      efectivo_vendido: monto_entrega_bs,
      monto_caja_operativa: monto_caja_operativa,
      monto_caja_deposito: monto_caja_deposito,
      monto_recibido: monto_cobro_bs,
      recargo_percent: comision_percent,
      payment_group: "cashea_advance",
      currency: "VES",
      payment_details: {
        operation_type: "cashea_advance",
        payout: {
          account_id: payout_account.id,
          account_name: payout_account.name_with_cash_role,
          account_type: payout_account.account_type,
          amount: payout_amount.to_d.to_f,
          payment_date: payout_date.iso8601,
          reference: payout_reference,
          include_commission: include_commission,
          commission_amount: payout_commission_amount.to_d.to_f,
        },
        cashea: {
          account_id: cashea_account.id,
          line: selected_line,
          initial_usd: initial_usd.to_d.to_f,
          total_usd: monto_cobro_usd.to_d.to_f,
          installments: installments.map { |row| { amount_usd: row[:amount_usd].to_d.to_f, due_on: row[:due_on].iso8601 } },
        },
        incoming_payments: payment_rows.map do |row|
          {
            account_id: row[:account].id,
            account_name: row[:account].name_with_cash_role,
            account_type: row[:account].account_type,
            amount: row[:amount].to_d.to_f,
            method: row[:method],
            reference: row[:reference],
            payment_date: row[:payment_date].iso8601,
          }
        end,
      },
      occurred_at: Time.current,
    )

    CambioEfectivo.transaction do
      cambio_efectivo.save!

      payout_occurred_at = occurred_at_for_date(payout_date)
      payout_movement_attrs = {
        cambio_efectivo: cambio_efectivo,
        movement_kind: "expense",
        amount: payout_amount,
        description: "Salida por avance Cashea [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
        occurred_at: payout_occurred_at,
      }
      if payout_account.account_type == "bank_account"
        payout_movement_attrs[:payment_method] = "transfer"
        payout_movement_attrs[:reference] = payout_reference
      end
      payout_account.account_movements.create!(payout_movement_attrs)

      if payout_commission_amount.positive?
        payout_account.account_movements.create!(
          cambio_efectivo: cambio_efectivo,
          movement_kind: "expense",
          amount: payout_commission_amount,
          description: "Comision de salida por avance Cashea [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
          payment_method: "transfer",
          reference: payout_reference,
          occurred_at: payout_occurred_at,
        )
      end

      payment_rows.each do |row|
        movement_attrs = {
          cambio_efectivo: cambio_efectivo,
          movement_kind: "income",
          amount: row[:amount],
          description: "Ingreso por avance Cashea [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
          occurred_at: occurred_at_for_date(row[:payment_date]),
        }

        if row[:account].account_type == "bank_account"
          movement_attrs[:payment_method] = row[:method]
          movement_attrs[:reference] = row[:reference]
        elsif row[:account].account_type == "cash_box"
          movement_attrs[:payment_method] = "cash"
        elsif row[:account].account_type == "pos"
          movement_attrs[:payment_method] = "pos"
        elsif row[:account].account_type == "biopago"
          movement_attrs[:payment_method] = "biopago"
        end

        row[:account].account_movements.create!(movement_attrs)
      end

      create_cashea_advance_installment_debts!(
        cambio_efectivo: cambio_efectivo,
        installments: installments,
        issued_on: payout_date,
        selected_line: selected_line,
      )
    end

    render json: {
      id: cambio_efectivo.id,
      message: "Avance Cashea registrado correctamente.",
    }, status: :created
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record&.errors&.full_messages&.to_sentence.presence || e.message }, status: :unprocessable_entity
  end

  def destroy
    CambioEfectivo.transaction do
      destroy_related_cashea_advance_records!(@cambio_efectivo)
      AccountMovement.where(cambio_efectivo_id: @cambio_efectivo.id).find_each(&:destroy!)
      @cambio_efectivo.destroy!
    end

    redirect_to historial_ventas_path, notice: "Operacion eliminada y movimientos/deudas relacionados fueron revertidos."
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => e
    redirect_to historial_ventas_path, alert: e.message.presence || "No se pudo eliminar la operacion de pasarela."
  end

  private

  def set_cambio_efectivo
    @cambio_efectivo = current_business.cambio_efectivos.find(params[:id])
  end

  def authorize_destroy!
    return if current_user_admin?

    return if @cambio_efectivo&.cash_shift&.open? && @cambio_efectivo.user_id == Current.user&.id

    deny_access("No tienes permisos para eliminar esta operacion de pasarela.")
    return
  end

  def ensure_can_manage_cash_exchange!
    unless current_user_admin? || current_user_manager?
      return render json: { error: "Solo encargado o administrador pueden usar la pasarela de cambios." }, status: :forbidden
    end
  end

  def ensure_can_manage_cashea_advance!
    return if current_user_admin?

    render json: { error: "Solo administrador puede registrar avances Cashea." }, status: :forbidden
  end

  def cambio_efectivo_params
    params.require(:cambio_efectivo).permit(
      :efectivo_vendido,
      :monto_caja_operativa,
      :monto_caja_deposito,
      :monto_cuenta_origen,
      :monto_recibido,
      :recargo_percent,
      :delivery_target,
      :delivery_option,
      :payment_group,
      payments: %i[account_id amount method reference payment_date],
    )
  end

  def cashea_advance_params
    params.require(:cambio_efectivo).permit(
      :monto_entrega_bs,
      :comision_percent,
      :monto_cobro_bs,
      payout: %i[account_id amount payment_date reference include_commission],
      cashea: [:account_id, :selected_line, :initial_usd, { installments: %i[amount_usd due_on] }],
      payments: %i[account_id amount method reference payment_date],
    )
  end

  def normalize_delivery_option(raw_option, fallback_target = nil)
    value = raw_option.to_s
    return 'cash' if value == 'cash'
    return 'mobile_other_banks' if value == 'mobile_other_banks'
    return 'third_party_bancamiga' if value == 'third_party_bancamiga'

    fallback = fallback_target.to_s
    return 'mobile_other_banks' if fallback == 'digital'

    'cash'
  end

  def delivery_target_from_option(delivery_option)
    delivery_option == 'cash' ? 'cash' : 'digital'
  end

  def delivery_option_requires_mobile_commission?(delivery_option)
    delivery_option == 'mobile_other_banks'
  end

  def payment_group_allowed_for_delivery_target?(payment_group:, delivery_target:)
    return %w[bank pos_biopago].include?(payment_group) if delivery_target == 'cash'

    %w[cash pos_biopago].include?(payment_group)
  end

  def payment_account_allowed?(account:, payment_group:, delivery_target:)
    account_type = account.account_type.to_s

    if delivery_target == 'cash'
      return account_type == 'bank_account' if payment_group == 'bank'

      return %w[biopago pos].include?(account_type)
    end

    return account_type == 'cash_box' if payment_group == 'cash'

    %w[biopago pos].include?(account_type)
  end

  def payment_method_for_account(account:, payment_group:, raw_method:)
    account_type = account.account_type.to_s

    return raw_method.to_s if account_type == 'bank_account' && payment_group == 'bank'
    return 'cash' if account_type == 'cash_box'
    return 'pos' if account_type == 'pos'
    return 'biopago' if account_type == 'biopago'

    raw_method.to_s
  end

  def parse_decimal(value, default: 0)
    return default.to_d if value.nil?
    return value.to_d if value.is_a?(Numeric)

    cleaned = value.to_s.strip.tr(",", ".")
    BigDecimal(cleaned)
  rescue ArgumentError
    default.to_d
  end

  def parse_payment_date(raw_value)
    return nil if raw_value.blank?

    return raw_value if raw_value.is_a?(Date)

    return raw_value.to_date if raw_value.is_a?(Time) || raw_value.is_a?(DateTime)

    raw_value = raw_value.to_s.strip
    return Date.parse(raw_value) if raw_value.match?(/^\d{4}-\d{2}-\d{2}$/)

    if raw_value.match?(/^\d{2}[\/-]\d{2}[\/-]\d{4}$/)
      normalized = raw_value.tr('/', '-')
      return Date.strptime(normalized, "%d-%m-%Y")
    end

    nil
  rescue ArgumentError
    nil
  end

  def normalize_cashea_installments(rows)
    rows.filter_map do |row|
      amount = parse_decimal(row[:amount_usd], default: 0).round(2)
      due_on = parse_payment_date(row[:due_on])
      next if amount <= 0 || due_on.blank?

      { amount_usd: amount, due_on: due_on }
    end
  end

  def payment_method_for_incoming_payment(account, raw_method)
    account_type = account.account_type.to_s
    if account_type == "bank_account"
      method = raw_method.to_s
      return "mobile_payment" if %w[mobile mobile_payment].include?(method)
      return "transfer" if method == "transfer"

      return "transfer"
    end
    return "cash" if account_type == "cash_box"
    return "pos" if account_type == "pos"
    return "biopago" if account_type == "biopago"

    raw_method.to_s
  end

  def occurred_at_for_date(date_value)
    date = date_value.is_a?(Date) ? date_value : parse_payment_date(date_value)
    return Time.current if date.blank?

    Time.current.in_time_zone("America/Caracas").change(year: date.year, month: date.month, day: date.day)
  end

  def calculated_transfer_commission(amount_from, from_account:)
    account = from_account
    percent = account.send_commission_percent.to_d
    minimum = account.send_commission_min.to_d
    rounding = account.send_commission_rounding.to_s.presence || "superior"

    raw_commission = amount_from.to_d * (percent / 100)
    cents = case rounding
            when "inferior"
              (raw_commission * 100).floor
            else
              (raw_commission * 100).round
            end

    rounded_commission = (BigDecimal(cents.to_s) / 100).round(2)
    [rounded_commission, minimum].max.round(2)
  end

  def create_cashea_advance_installment_debts!(cambio_efectivo:, installments:, issued_on:, selected_line:)
    rows = Array(installments)
    return if rows.empty?

    cashea_cliente = cashea_receivable_cliente!
    group_token = cashea_receivable_group_token_for_advances(cashea_cliente)
    normalized_line = selected_line.to_s.strip.downcase

    rows.each_with_index do |installment, index|
      amount = installment[:amount_usd].to_d.round(2)
      next unless amount.positive?

      debt_attrs = {
        name: "Cuota Cashea Avance ##{cambio_efectivo.id} - #{index + 1}",
        description: "Cuota Cashea avance ##{cambio_efectivo.id} - #{index + 1} (Linea #{normalized_line}) [CASHEA] [CASHEA_ADVANCE] [LINEA:#{normalized_line}] [CAMBIO_EFECTIVO:#{cambio_efectivo.id}]",
        debt_kind: "receivable",
        amount: amount,
        currency: "USD",
        issued_on: issued_on,
        due_on: installment[:due_on],
        cliente: cashea_cliente,
      }
      debt_attrs[:group_token] = group_token if group_token.present?

      current_business.debts.create!(debt_attrs)
    end
  end

  def cashea_receivable_cliente!
    cashea_name = "Grupo Cashea VE, C.A"
    existing_cliente = current_business.clientes.where("LOWER(name) = ?", cashea_name.downcase).order(:id).first
    return existing_cliente if existing_cliente.present?

    current_business.clientes.create!(
      name: cashea_name,
      document_type: "J",
      document_number: nil,
      phone: nil,
      address: nil,
    )
  end

  def generated_debt_group_token
    "CASHEA_ADV_#{SecureRandom.hex(10).upcase}"
  end

  def cashea_receivable_group_token_for_advances(cashea_cliente)
    return nil unless Debt.column_names.include?("group_token")

    active_rows = current_business
      .debts
      .where(debt_kind: "receivable", cliente_id: cashea_cliente.id, currency: "USD")
      .where.not(group_token: [nil, ""])
      .includes(:debt_payments)
      .to_a
      .select { |debt| debt.balance.to_d > 0.01.to_d }

    if active_rows.any?
      grouped = active_rows.group_by { |debt| debt.group_token.to_s.strip }
      selected = grouped.max_by do |_token, debts|
        debts.map { |debt| debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1) }.max
      end
      selected_token = selected&.first.to_s.strip
      return selected_token if selected_token.present?
    end

    generated_debt_group_token
  end

  def destroy_related_cashea_advance_records!(cambio_efectivo)
    tag = "[CAMBIO_EFECTIVO:#{cambio_efectivo.id}]"
    current_business.debts.where("description LIKE ?", "%#{tag}%").find_each(&:destroy!)
  end

  def initialize_date_filters
    @selected_fecha_desde = parse_filter_date(params[:fecha_desde])
    @selected_fecha_hasta = parse_filter_date(params[:fecha_hasta])

    if @selected_fecha_desde.present? && @selected_fecha_hasta.present? && @selected_fecha_desde > @selected_fecha_hasta
      @selected_fecha_desde, @selected_fecha_hasta = @selected_fecha_hasta, @selected_fecha_desde
    end

    @selected_fecha_desde_value = normalized_filter_date_value(params[:fecha_desde], @selected_fecha_desde)
    @selected_fecha_hasta_value = normalized_filter_date_value(params[:fecha_hasta], @selected_fecha_hasta)
    @date_filters_applied = [
      params[:fecha_desde].to_s.strip,
      params[:fecha_hasta].to_s.strip,
    ].any?(&:present?)
  end

  def apply_date_filters(scope)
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
end
