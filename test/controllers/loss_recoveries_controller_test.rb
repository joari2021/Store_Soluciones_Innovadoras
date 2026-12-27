require 'test_helper'
require 'securerandom'

class LossRecoveriesControllerTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = ['users']
  fixtures :users

  setup do
    @business = Business.create!(name: "Negocio Perdidas #{SecureRandom.hex(4)}")
    @admin_user, @admin_password = create_admin_user!(business: @business, prefix: 'lossadmin')
    @category = @business.categorias.create!(nombre: "Categoria #{SecureRandom.hex(3)}")

    @source_producto = create_producto_with_stock!(
      descripcion: "Producto origen #{SecureRandom.hex(2)}",
      quantity: 10
    )
    @target_producto = create_producto_with_stock!(
      descripcion: "Producto destino #{SecureRandom.hex(2)}",
      quantity: 4
    )
  end

  test 'stock_exchange swaps total quantities between products' do
    login!(@admin_user, @admin_password)

    post stock_exchange_loss_recoveries_path, params: {
      source_producto_id: @source_producto.id,
      target_producto_id: @target_producto.id,
      quantity: '3',
      occurred_on: Time.current.in_time_zone('America/Caracas').to_date.strftime('%d-%m-%Y')
    }, as: :json

    assert_response :success
    payload = JSON.parse(response.body)
    assert_equal true, payload.fetch('success')

    @source_producto.reload
    @target_producto.reload

    assert_equal BigDecimal('7'), @source_producto.total_quantity.to_d
    assert_equal BigDecimal('7'), @target_producto.total_quantity.to_d

    exchange_lots = StockLot
                    .joins(:producto)
                    .where(productos: { business_id: @business.id })
                    .where("stock_lots.description LIKE ?", "Lote de intercambio de existencias [RECUPERACION]%")
    assert_equal 1, exchange_lots.count
  end

  test 'exchange_history lists saved exchanges' do
    login!(@admin_user, @admin_password)

    post stock_exchange_loss_recoveries_path, params: {
      source_producto_id: @source_producto.id,
      target_producto_id: @target_producto.id,
      quantity: '3',
      occurred_on: Time.current.in_time_zone('America/Caracas').to_date.strftime('%d-%m-%Y')
    }, as: :json

    get exchange_history_loss_recoveries_path

    assert_response :success
    assert_select 'h1', text: /Historial de intercambios/
    assert_select 'td', text: /#{Regexp.escape(@source_producto.display_name_with_presentation)}/
    assert_select 'td', text: /#{Regexp.escape(@target_producto.display_name_with_presentation)}/
    assert_select 'td', text: '3'
  end

  test 'index shows sales difference summary with undelivered change and shortage discounts' do
    login!(@admin_user, @admin_password)

    create_paid_sale_with_payments!(
      total_usd: 100,
      payment_in_usd: 120,
      payment_out_usd: 0,
    )

    create_paid_sale_with_payments!(
      total_usd: 50,
      payment_in_usd: 45,
      payment_out_usd: 0,
      checkout_discount: {
        amount: 5,
        currency: 'USD',
        reason: 'exoneracion_de_faltante',
      },
    )

    get loss_recoveries_path

    assert_response :success
    assert_select 'p', text: /Diferencias en ventas/

    expected_undelivered_change = ApplicationController.helpers.number_to_currency(20, unit: '$ ')
    expected_shortage_discount = ApplicationController.helpers.number_to_currency(5, unit: '$ ')
    expected_net = ApplicationController.helpers.number_to_currency(15, unit: '$ ')

    assert_includes @response.body, "Sobrantes: <span class=\"font-semibold\">#{expected_undelivered_change}</span>"
    assert_includes @response.body, "Faltantes: <span class=\"font-semibold\">#{expected_shortage_discount}</span>"
    assert_includes @response.body, "Total: #{expected_net}"
  end

  test 'index excludes invisible recovery excess from undelivered change summary' do
    login!(@admin_user, @admin_password)

    create_paid_sale_with_payments!(
      total_usd: 110,
      payment_in_usd: 120,
      payment_out_usd: 0,
      loss_recovery: {
        applied: true,
        excess_usd: 10,
      },
    )

    get loss_recoveries_path

    assert_response :success
    expected_undelivered_change = ApplicationController.helpers.number_to_currency(0, unit: '$ ')
    expected_net = ApplicationController.helpers.number_to_currency(0, unit: '$ ')

    assert_includes @response.body, "Sobrantes: <span class=\"font-semibold\">#{expected_undelivered_change}</span>"
    assert_includes @response.body, "Total: #{expected_net}"
  end

  private

  def create_paid_sale_with_payments!(total_usd:, payment_in_usd:, payment_out_usd:, checkout_discount: nil, loss_recovery: nil)
    variation = @source_producto.product_variations.order(:id).first
    notes_payload = {}
    if checkout_discount.present?
      notes_payload['checkout_discount'] = {
        'amount' => checkout_discount[:amount].to_d.round(2).to_f,
        'currency' => checkout_discount[:currency].to_s,
        'reason' => checkout_discount[:reason].to_s,
      }
    end
    if loss_recovery.present?
      notes_payload['loss_recovery'] = {
        'applied' => ActiveModel::Type::Boolean.new.cast(loss_recovery[:applied]),
        'excess_usd' => loss_recovery[:excess_usd].to_d.round(2).to_f,
      }
    end

    sale = @business.ventas.create!(
      status: 'paid',
      base_currency: 'USD',
      tasa_dolar: 40,
      vat_mode: 'none',
      vat_rate: 0.16,
      notes: notes_payload.to_json,
    )

    sale.venta_items.create!(
      producto: @source_producto,
      product_variation: variation,
      product_name: @source_producto.descripcion,
      variation_name: variation.description.to_s,
      quantity: 1,
      unit_price_usd: total_usd.to_d.round(2),
      subtotal_usd: total_usd.to_d.round(2),
      unit_price_base_amount: total_usd.to_d.round(2),
      unit_price_base_currency: 'USD',
      exento: false,
    )
    sale.save!

    sale.venta_payments.create!(
      payment_method: 'cash',
      amount_usd: payment_in_usd.to_d.round(2),
      amount_original: payment_in_usd.to_d.round(2),
      currency: 'USD',
      payment_kind: 'in',
    )

    if payment_out_usd.to_d.positive?
      sale.venta_payments.create!(
        payment_method: 'cash',
        amount_usd: payment_out_usd.to_d.round(2),
        amount_original: payment_out_usd.to_d.round(2),
        currency: 'USD',
        payment_kind: 'out',
      )
    end

    sale
  end

  def create_producto_with_stock!(descripcion:, quantity:)
    producto = @business.productos.create!(
      categoria: @category,
      descripcion: descripcion,
      presentation: :unidad,
      cant_presentation: 1,
      general_safety_stock: 0,
      show_in_catalog: true
    )
    variation = producto.product_variations.order(:id).first

    lot = producto.stock_lots.create!(
      factura_item_id: nil,
      unit_cost_usd: 1,
      quantity_in: quantity,
      quantity_remaining: quantity,
      purchased_at: Time.current,
      supplier_name: 'Inicial test',
      description: 'Lote inicial test'
    )
    lot.stock_lot_variations.create!(
      product_variation_id: variation.id,
      variation_description: variation.description.to_s,
      quantity_in: quantity,
      quantity_remaining: quantity
    )
    lot.sync_quantity_remaining_from_variations!

    producto
  end

  def create_admin_user!(business:, prefix:)
    password = 'ClaveSegura1!'
    normalized_prefix = prefix.to_s.gsub(/[^a-z]/i, '').downcase.first(6).presence || 'admin'
    suffix = SecureRandom.hex(2)
    user = User.create!(
      email: "#{normalized_prefix}-#{SecureRandom.hex(4)}@example.com",
      username: "#{normalized_prefix}#{suffix}",
      password: password,
      password_confirmation: password,
      business: business,
      admin: true,
      personal: false,
      active: true,
      full_name: "Administrador #{prefix}"
    )

    [user, password]
  end

  def login!(user, password)
    post sessions_path, params: { login: user.email, password: password }
  end
end
