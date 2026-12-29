namespace :cashea do
  desc "Reconstruye pagos Cashea perdidos desde movimientos de cuenta (usa APPLY=1 para ejecutar)"
  task repair_deleted_financing_payments: :environment do
    apply = ActiveModel::Type::Boolean.new.cast(ENV["APPLY"])
    business_id = ENV["BUSINESS_ID"].to_i
    allow_placeholder_reference = ActiveModel::Type::Boolean.new.cast(ENV["ALLOW_PLACEHOLDER_REFERENCE"])

    businesses = if business_id.positive?
      Business.where(id: business_id)
    else
      Business.all
    end

    if businesses.blank?
      puts "No se encontraron negocios para procesar."
      next
    end

    puts "Modo: #{apply ? 'APLICAR' : 'SIMULACION'}"

    businesses.find_each do |business|
      cashea_client_ids = business.clientes.where("LOWER(name) LIKE ?", "%cashea%").pluck(:id)
      next if cashea_client_ids.blank?

      candidate_debts_scope = business.debts.where(debt_kind: "receivable", cliente_id: cashea_client_ids)
      next if candidate_debts_scope.blank?

      candidate_debts = candidate_debts_scope.to_a
      debt_ids = candidate_debts.map(&:id)
      debts_by_id = candidate_debts.index_by(&:id)
      active_target_debts = candidate_debts.select { |debt| debt.balance.to_d > 0.01.to_d }
      next if active_target_debts.blank?

      movements_scope = AccountMovement
        .joins(:account)
        .where(accounts: { business_id: business.id })
        .where(movement_kind: "income")
        .where("account_movements.description ILIKE ?", "%[DEBT:%")
        .order(occurred_at: :asc, created_at: :asc, id: :asc)

      recovered_count = 0
      relinked_count = 0
      skipped_count = 0

      movements_scope.find_each do |movement|
        description = movement.description.to_s
        tagged_debt_id = description[/\[DEBT:(\d+)\]/i, 1].to_i
        next unless tagged_debt_id.positive?

        source_debt = debts_by_id[tagged_debt_id]
        next if source_debt.blank?

        tagged_dp_id = description[/\[DP:(\d+)\]/i, 1].to_i
        if tagged_dp_id.positive? && DebtPayment.exists?(id: tagged_dp_id)
          skipped_count += 1
          next
        end

        if DebtPayment.where("notes ILIKE ?", "%[RECOVERED_FROM_AM:#{movement.id}]%").exists?
          skipped_count += 1
          next
        end

        target_debt = pick_target_debt_for_recovery(
          active_debts: active_target_debts,
          source_debt: source_debt,
          movement: movement
        )
        if target_debt.blank?
          skipped_count += 1
          next
        end

        payment_method = normalized_payment_method_for_recovery(
          raw_method: movement.payment_method,
          account_type: movement.account.account_type
        )
        reference = movement.reference.to_s.strip
        if movement.account.account_type == "bank_account" && !reference.match?(/\A\d{4}\z/)
          if allow_placeholder_reference
            reference = "0000"
          else
            skipped_count += 1
            puts "[SKIP][business=#{business.id}] movimiento #{movement.id}: referencia bancaria invalida."
            next
          end
        end

        if apply
          payment = target_debt.debt_payments.new(
            account: movement.account,
            amount: movement.amount.to_d.round(2),
            currency: movement.account.currency,
            payment_method: payment_method,
            reference: reference.presence,
            occurred_at: movement.occurred_at,
            notes: "[RECOVERED_FROM_AM:#{movement.id}]#{tagged_dp_id.positive? ? " [LEGACY_DP:#{tagged_dp_id}]" : ''}",
          )
          payment.skip_account_movement = true
          payment.save!
        end

        recovered_count += 1
      rescue ActiveRecord::RecordInvalid => e
        skipped_count += 1
        puts "[SKIP][business=#{business.id}] movimiento #{movement.id}: #{e.record.errors.full_messages.to_sentence}"
      end

      DebtPayment
        .joins(:debt)
        .where(debts: { business_id: business.id })
        .find_each do |payment|
          movement = AccountMovement
            .joins(:account)
            .where(accounts: { business_id: business.id })
            .where("account_movements.description ILIKE ?", "%[DP:#{payment.id}]%")
            .order(id: :desc)
            .first
          next if movement.blank?

          description = movement.description.to_s
          tagged_debt_id = description[/\[DEBT:(\d+)\]/i, 1].to_i
          tagged_debt = tagged_debt_id.positive? ? business.debts.find_by(id: tagged_debt_id) : nil
          tagged_is_cashea = tagged_debt.present? &&
                             tagged_debt.debt_kind.to_s == "receivable" &&
                             cashea_client_ids.include?(tagged_debt.cliente_id.to_i)
          movement_mentions_cashea = description.downcase.include?("cashea")
          next unless tagged_is_cashea || movement_mentions_cashea

          current_debt = payment.debt
          current_is_cashea = current_debt.present? &&
                              current_debt.debt_kind.to_s == "receivable" &&
                              cashea_client_ids.include?(current_debt.cliente_id.to_i)
          next if current_is_cashea

          target_pool = active_target_debts.select do |debt|
            debt.currency.to_s.upcase == current_debt&.currency.to_s.upcase
          end
          target_debt = pick_first_with_balance(target_pool.presence || active_target_debts)
          next if target_debt.blank?

          payment.update!(debt: target_debt) if apply
          relinked_count += 1
        rescue ActiveRecord::RecordInvalid => e
          skipped_count += 1
          puts "[SKIP][business=#{business.id}] dp #{payment.id}: #{e.record.errors.full_messages.to_sentence}"
        end

      puts "[business=#{business.id}] recuperados=#{recovered_count} reubicados=#{relinked_count} omitidos=#{skipped_count}"
    end
  end

  def pick_target_debt_for_recovery(active_debts:, source_debt:, movement:)
    same_token = active_debts.select do |debt|
      debt.group_token.to_s.strip.present? &&
        debt.group_token.to_s.strip == source_debt.group_token.to_s.strip &&
        debt.currency.to_s.upcase == source_debt.currency.to_s.upcase
    end
    return pick_first_with_balance(same_token) if same_token.any?

    same_currency = active_debts.select { |debt| debt.currency.to_s.upcase == source_debt.currency.to_s.upcase }
    return pick_first_with_balance(same_currency) if same_currency.any?

    chronological = active_debts.sort_by do |debt|
      [
        debt.issued_on || debt.created_at&.to_date || Date.new(1970, 1, 1),
        debt.created_at || Time.zone.at(0),
        debt.id.to_i
      ]
    end
    pick_first_with_balance(chronological)
  end

  def pick_first_with_balance(debts)
    Array(debts).find { |debt| debt.balance.to_d > 0.01.to_d } || Array(debts).first
  end

  def normalized_payment_method_for_recovery(raw_method:, account_type:)
    account_type = account_type.to_s
    method = raw_method.to_s

    return nil unless account_type == "bank_account"
    return "mobile_payment" if %w[mobile mobile_payment].include?(method)
    return "transfer" if %w[transfer third_party_transfer interbank_transfer].include?(method)

    "transfer"
  end
end
