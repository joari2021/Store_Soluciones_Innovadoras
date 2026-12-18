class Producto < ApplicationRecord
  include PgSearch::Model

  belongs_to :business
  belongs_to :global_product, optional: true
  belongs_to :categoria
  belongs_to :profit_margin_preset, optional: true
  has_one_attached :foto
  has_many :supplier_products, dependent: :destroy
  has_many :suppliers, through: :supplier_products
  has_many :product_variations, dependent: :destroy
  has_many :stock_lots, dependent: :destroy
  has_many :stock_lot_variations, through: :stock_lots
  has_many :product_usages, dependent: :destroy
  has_many :bottle_stock_movements, dependent: :restrict_with_error
  has_many :venta_items, dependent: :nullify
  has_many :ventas, through: :venta_items
  has_many :service_product_expenses, dependent: :nullify
  has_many :inventory_audit_items, dependent: :nullify
  has_many :pack_unwraps_as_pack,
           class_name: 'PackUnwrap',
           foreign_key: :pack_producto_id,
           dependent: :restrict_with_error,
           inverse_of: :pack_producto
  has_many :pack_unwraps_as_unit,
           class_name: 'PackUnwrap',
           foreign_key: :unit_producto_id,
           dependent: :restrict_with_error,
           inverse_of: :unit_producto

  enum :presentation, { unidad: 0, pack: 1, kg: 2 }, default: :unidad

  accepts_nested_attributes_for :product_variations, allow_destroy: true

  has_many :purchase_invoice_items, class_name: 'PurchaseInvoiceItem', foreign_key: :producto_id, dependent: :nullify

  scope :active_for_operations, lambda {
    scope = all
    scope = scope.where(retired_at: nil) if column_names.include?('retired_at')
    scope
  }

  validates :descripcion, presence: true
  validates :cant_presentation,
            numericality: { only_integer: true, greater_than: 0 }
  validates :porcentaje_ganancia,
            numericality: { greater_than_or_equal_to: 0 },
            allow_nil: true
  validates :general_safety_stock,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  before_validation :ensure_default_variation, on: :create
  before_validation :normalize_presentation_values
  before_validation :normalize_general_safety_stock
  before_validation :normalize_localized_monetary_fields
  pg_search_scope :whose_name_starts_with,
                  against: {
                    descripcion: 'A'
                  },
                  using: {
                    tsearch: { prefix: true }
                  }

  # Helper de conversion cuando haga falta mostrar valores en Bs
  def calcular_precio_bs(valor_en_dolares)
    tasa = TasaCambio.latest_value('Dolar BCV') || 0
    (valor_en_dolares * tasa).round(2)
  end

  def total_quantity
    if stock_lots.loaded?
      total_from_loaded_lot_variations = 0.to_d
      has_loaded_lot_variations = false

      stock_lots.each do |lot|
        next unless lot.association(:stock_lot_variations).loaded?

        has_loaded_lot_variations = true
        total_from_loaded_lot_variations += lot.stock_lot_variations.sum { |row| row.quantity_remaining.to_d }
      end

      return total_from_loaded_lot_variations if has_loaded_lot_variations && total_from_loaded_lot_variations.positive?

      total_from_loaded_lots = stock_lots.sum { |lot| lot.quantity_remaining.to_d }
      return total_from_loaded_lots if total_from_loaded_lots.positive?
    end

    total_from_variations = if stock_lot_variations.loaded?
                              stock_lot_variations.sum { |row| row.quantity_remaining.to_d }
                            else
                              stock_lot_variations.sum(:quantity_remaining).to_d
                            end
    return total_from_variations if total_from_variations.positive?

    if stock_lots.loaded?
      stock_lots.sum { |lot| lot.quantity_remaining.to_d }
    else
      stock_lots.sum(:quantity_remaining).to_d
    end
  end

  def presentation_display_suffix
    return '(unidad)' if unidad?
    return '(1 kg)' if kg?

    "(pack de #{cant_presentation.to_i} unid)"
  end

  def display_name_with_presentation
    "#{descripcion} #{presentation_display_suffix}".squish
  end

  def inventory_lots
    stock_lots.ordered_fifo
  end

  def inventory_remaining_quantity
    stock_lots.sum(:quantity_remaining)
  end

  def highest_active_lot_unit_cost_usd
    lots = stock_lots.loaded? ? stock_lots : stock_lots.includes(:stock_lot_variations)
    max_cost = nil

    lots.each do |lot|
      variation_rows = lot.stock_lot_variations.loaded? ? lot.stock_lot_variations : lot.stock_lot_variations.to_a
      available_quantity = if variation_rows.any?
                             variation_rows.sum { |row| row.quantity_remaining.to_d }
                           else
                             lot.quantity_remaining.to_d
                           end
      next unless available_quantity.positive?

      unit_cost = lot.unit_cost_usd.to_d
      max_cost = unit_cost if max_cost.nil? || unit_cost > max_cost
    end

    max_cost
  end

  def target_margin_percentage
    preset_percentage = if self.class.reflect_on_association(:profit_margin_preset).present? && respond_to?(:profit_margin_preset)
                          profit_margin_preset&.percentage
                        end
    return preset_percentage.to_d if preset_percentage.present?

    return nil if porcentaje_ganancia.blank?

    porcentaje_ganancia.to_d
  end

  def expected_price_usd_from_target_margin(cost_usd = highest_active_lot_unit_cost_usd)
    return nil unless cost_usd.to_d.positive?

    margin = target_margin_percentage
    return nil if margin.nil?

    (cost_usd.to_d * (1 + margin / 100)).round(2)
  end

  def below_target_margin_for_highest_active_lot?
    highest_cost = highest_active_lot_unit_cost_usd
    expected_price = expected_price_usd_from_target_margin(highest_cost)
    return false if expected_price.nil?

    precio_venta_usd.to_d < expected_price
  end

  def consume_variation_stock!(variation_id:, quantity_units:)
    consume_variation_stock_internal!(variation_id: variation_id, quantity_units: quantity_units, with_breakdown: false)
    nil
  end

  def consume_variation_stock_with_breakdown!(variation_id:, quantity_units:)
    consume_variation_stock_internal!(variation_id: variation_id, quantity_units: quantity_units, with_breakdown: true)
  end

  def local_origin?
    source_business_id.blank? && source_product_id.blank?
  end

  def has_historical_references?
    venta_items.exists? ||
      purchase_invoice_items.exists? ||
      inventory_audit_items.exists? ||
      product_usages.exists? ||
      service_product_expenses.exists? ||
      bottle_stock_movements.exists? ||
      pack_unwraps_as_pack.exists? ||
      pack_unwraps_as_unit.exists?
  end

  def can_be_retired_for_operations?
    local_origin? && total_quantity.to_d <= 0
  end

  def retire_for_operations!(retired_at_time: Time.current)
    raise ActiveRecord::RecordInvalid.new(self), 'Solo se pueden retirar productos locales.' unless local_origin?
    raise ActiveRecord::RecordInvalid.new(self), 'No se puede retirar un producto con existencias mayores a cero.' if total_quantity.to_d.positive?

    attrs = { retired_at: retired_at_time }
    attrs[:show_in_catalog] = false if self.class.column_names.include?('show_in_catalog')
    attrs[:available] = false if self.class.column_names.include?('available')
    attrs[:allow_unpack] = false if self.class.column_names.include?('allow_unpack')

    update!(attrs)
  end

  private

  def consume_variation_stock_internal!(variation_id:, quantity_units:, with_breakdown:)
    requested = quantity_units.to_d
    raise ActiveRecord::RecordInvalid.new(self), 'Cantidad inválida para descuento.' if requested <= 0

    remaining_to_consume = requested
    breakdown = []

    transaction do
      stock_lots.ordered_fifo.each do |lot|
        consumed = lot.consume_variation_units!(variation_id: variation_id, quantity_units: remaining_to_consume)
        if with_breakdown && consumed.positive?
          breakdown << {
            stock_lot_id: lot.id,
            quantity: consumed.to_d,
            unit_cost_usd: lot.unit_cost_usd.to_d,
          }
        end
        remaining_to_consume -= consumed
        break if remaining_to_consume <= 0
      end

      if remaining_to_consume > 0
        raise ActiveRecord::RecordInvalid.new(self),
              "Stock insuficiente para la variación seleccionada (faltan #{remaining_to_consume.to_f.round(4)} unidades)."
      end
    end

    with_breakdown ? breakdown : nil
  end

  def ensure_default_variation
    return if product_variations.any?

    product_variations.build(description: 'Unica', safety_stock: 0)
  end

  def normalize_presentation_values
    self.presentation = :unidad if presentation.blank?
    self.cant_presentation = 1 if cant_presentation.blank?
    self.cant_presentation = 1 if unidad? || kg?
  end

  def normalize_general_safety_stock
    self[:general_safety_stock] = general_safety_stock.present? ? general_safety_stock.to_i : 0
  end

  def normalize_localized_monetary_fields
    self.precio_venta_usd = normalize_localized_decimal(precio_venta_usd_before_type_cast)
    porcentaje_raw = if respond_to?(:porcentaje_ganancia_before_type_cast)
                       porcentaje_ganancia_before_type_cast
                     else
                       porcentaje_ganancia
                     end
    self.porcentaje_ganancia = normalize_localized_decimal(porcentaje_raw)
  end

  def normalize_localized_decimal(raw_value)
    return raw_value if raw_value.blank? || raw_value.is_a?(Numeric)

    compact = raw_value.to_s.strip.gsub(/\s+/, '').gsub(/[^\d,.-]/, '')
    return nil if compact.blank?

    normalized = if compact.include?(',')
                   compact.delete('.').tr(',', '.')
                 elsif compact.count('.') > 1 && compact.split('.').drop(1).all? { |group| group.length == 3 }
                   compact.delete('.')
                 else
                   compact
                 end

    BigDecimal(normalized)
  rescue ArgumentError
    raw_value
  end
end
