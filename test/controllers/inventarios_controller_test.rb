require 'test_helper'
require 'securerandom'

class InventariosControllerTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = ['users']
  fixtures :users

  setup do
    @business = Business.create!(name: "Negocio Inventario #{SecureRandom.hex(4)}")
    @admin_user, @admin_password = create_admin_user!(business: @business, prefix: 'inventario-admin')
    @category = @business.categorias.create!(nombre: "Categoria #{SecureRandom.hex(3)}")

    @faltante_producto = create_producto!(
      descripcion: "Refresco Cola #{SecureRandom.hex(2)}",
      presentation: :pack,
      cant_presentation: 6
    )
    @sobrante_producto = create_producto!(
      descripcion: "Agua Mineral #{SecureRandom.hex(2)}",
      presentation: :unidad,
      cant_presentation: 1
    )
    @exacto_producto = create_producto!(
      descripcion: "Producto Exacto #{SecureRandom.hex(2)}",
      presentation: :pack,
      cant_presentation: 4
    )

    @audit = @business.inventory_audits.create!(
      user: @admin_user,
      status: :finished,
      started_at: 1.hour.ago,
      finished_at: Time.current
    )

    @audit.inventory_audit_items.create!(
      producto: @faltante_producto,
      status: :faltante,
      quantity_difference: 2.5,
      stock_sistema_momento: 12,
      audited_at: Time.current
    )
    @audit.inventory_audit_items.create!(
      producto: @sobrante_producto,
      status: :sobrante,
      quantity_difference: 3,
      stock_sistema_momento: 8,
      audited_at: Time.current
    )
    @audit.inventory_audit_items.create!(
      producto: @exacto_producto,
      status: :exacto,
      quantity_difference: 0,
      stock_sistema_momento: 20,
      audited_at: Time.current
    )
  end

  test 'finalizadas shows view button for each finished audit row' do
    login!(@admin_user, @admin_password)

    get finalizadas_inventarios_path

    assert_response :success
    assert_select "a[href='#{finalizada_detalle_inventarios_path(audit_id: @audit.id)}']", text: /Ver/, count: 1
  end

  test 'finalizada_detalle shows faltantes and sobrantes with quantities and hides exact products list' do
    login!(@admin_user, @admin_password)

    get finalizada_detalle_inventarios_path(audit_id: @audit.id)

    assert_response :success
    assert_select 'h2', text: /Productos faltantes/
    assert_select 'h2', text: /Productos sobrantes/
    assert_select 'p', text: /Refresco Cola .* \(pack de 6 unid\)/
    assert_select 'p', text: /Cantidad faltante:/
    assert_select 'p', text: /Cantidad sobrante:/
    assert_select 'p', text: /No se muestran en este detalle/
    assert_select '*', text: /Producto Exacto/, count: 0
  end

  private

  def create_producto!(descripcion:, presentation:, cant_presentation:)
    @business.productos.create!(
      categoria: @category,
      descripcion: descripcion,
      presentation: presentation,
      cant_presentation: cant_presentation,
      general_safety_stock: 0,
      show_in_catalog: true
    )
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
