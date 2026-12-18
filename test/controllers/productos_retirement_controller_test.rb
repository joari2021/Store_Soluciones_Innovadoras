require 'test_helper'
require 'securerandom'

class ProductosRetirementControllerTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = ['users']
  fixtures :users

  setup do
    @business = Business.create!(name: "Negocio Retiro #{SecureRandom.hex(4)}")
    @admin_user, @admin_password = create_admin_user!(business: @business, prefix: 'prodrt')
    @category = @business.categorias.create!(nombre: "Categoria #{SecureRandom.hex(3)}")

    @pack_producto = create_producto!(descripcion: "Pack #{SecureRandom.hex(2)}", presentation: :pack, cant_presentation: 6)
    @unit_producto = create_producto!(descripcion: "Unidad #{SecureRandom.hex(2)}", presentation: :unidad, cant_presentation: 1)

    @business.pack_unwraps.create!(
      pack_producto: @pack_producto,
      unit_producto: @unit_producto,
      user: @admin_user,
      cant_presentation: 6,
      total_packs_opened: 1,
      total_units_created: 6,
      performed_on: Date.current,
      performed_at: Time.current
    )
  end

  test 'destroy retires product with historical references and zero stock' do
    @pack_producto.update!(source_business_id: @business.id, source_product_id: 9999)
    login!(@admin_user, @admin_password)

    assert_no_difference('Producto.count') do
      delete producto_path(@pack_producto)
    end

    assert_redirected_to productos_path
    @pack_producto.reload
    assert @pack_producto.retired_at.present?
    assert_equal false, @pack_producto.show_in_catalog
  end

  test 'create_from_global reactivates retired imported product automatically' do
    global_product = GlobalProduct.create!(
      name: "Global #{SecureRandom.hex(3)}",
      presentation: :unidad,
      cant_presentation: 1,
      metadata: {
        'category_name' => @category.nombre,
        'fixed_margin_percentage' => '20',
        'sale_price_usd' => '2.5'
      }
    )

    retired_imported = @business.productos.create!(
      categoria: @category,
      descripcion: global_product.name,
      presentation: :unidad,
      cant_presentation: 1,
      general_safety_stock: 0,
      show_in_catalog: false,
      global_product_id: global_product.id
    )
    retired_imported.update!(retired_at: Time.current)

    login!(@admin_user, @admin_password)

    assert_no_difference('Producto.count') do
      post create_from_global_productos_path, params: { global_product_ids: [global_product.id] }
    end

    assert_redirected_to productos_path
    retired_imported.reload
    assert_nil retired_imported.retired_at
    assert_equal true, retired_imported.show_in_catalog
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
