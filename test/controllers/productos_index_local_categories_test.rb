require 'test_helper'
require 'securerandom'

class ProductosIndexLocalCategoriesTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = ['users']
  fixtures :users

  setup do
    @business = Business.create!(name: "Negocio Categorias #{SecureRandom.hex(4)}")
    @admin_user, @admin_password = create_admin_user!(business: @business, prefix: 'prodcat')
    @local_category = @business.categorias.create!(nombre: "Locales #{SecureRandom.hex(2)}")
    @imported_only_category = @business.categorias.create!(nombre: "Solo importados #{SecureRandom.hex(2)}")
    @empty_category = @business.categorias.create!(nombre: "Sin productos #{SecureRandom.hex(2)}")

    @business.productos.create!(
      categoria: @local_category,
      descripcion: "Producto local #{SecureRandom.hex(2)}",
      presentation: :unidad,
      cant_presentation: 1,
      general_safety_stock: 0,
      show_in_catalog: true
    )

    global_product = GlobalProduct.create!(
      name: "Global #{SecureRandom.hex(2)}",
      presentation: :unidad,
      cant_presentation: 1,
      metadata: {
        'category_name' => @imported_only_category.nombre,
        'fixed_margin_percentage' => '20',
        'sale_price_usd' => '2'
      }
    )

    @business.productos.create!(
      categoria: @imported_only_category,
      descripcion: global_product.name,
      presentation: :unidad,
      cant_presentation: 1,
      general_safety_stock: 0,
      show_in_catalog: true,
      global_product_id: global_product.id
    )
  end

  test 'index category chips show categories with products and hide empty categories' do
    login!(@admin_user, @admin_password)

    get productos_path

    assert_response :success
    assert_select "a[data-products-category-chip='true']", text: /#{Regexp.escape(@local_category.nombre)}/
    assert_select "a[data-products-category-chip='true']", text: /#{Regexp.escape(@imported_only_category.nombre)}/
    assert_select "a[data-products-category-chip='true']", text: /#{Regexp.escape(@empty_category.nombre)}/, count: 0
  end

  private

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
