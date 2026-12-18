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

  private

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
