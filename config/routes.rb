Rails.application.routes.draw do
  get "/login", to: "authentication/sessions#new", as: :new_session
  post "/login", to: "authentication/sessions#create", as: :sessions
  delete "/logout", to: "authentication/sessions#destroy", as: :logout

  get "/registro", to: "authentication/users#new", as: :new_user
  post "/registro", to: "authentication/users#create", as: :users
  get "/catalogo", to: "productos#catalogo", as: :catalogo_publico
  get "/system/status", to: "system#status", as: :system_status

  resources :tasa_cambios do
    collection do
      get :bcv_por_fecha
      get :rates_for_date
      post :scrape_bcv
      post :scrape_usdt
    end
  end

  resources :header_notifications, only: %i[destroy]

  resources :productos do
    member do
      get :sales_stats, path: "estadisticas-ventas"
    end

    collection do
      get :catalogo
      get :import_from_global, path: "importar-desde-global"
      post :create_from_global, path: "importar-desde-global"
      get :search
      get :export_excel
      get :internal_usages, path: "uso-interno"
      post :internal_usages, action: :create_internal_usage, path: "uso-interno"
      delete "uso-interno/:id", action: :destroy_internal_usage, as: :destroy_internal_usage
      get :bottle_controls, path: "control-botellas"
      post :bottle_controls, action: :create_bottle_control, path: "control-botellas"
      patch "control-botellas/:id", action: :update_bottle_control, as: :update_bottle_control
      get :unpack_packs, path: "destapar-pack"
      post :process_unpack, path: "destapar-pack"
      get :unpack_histories, path: "destapar-pack/historial"
      get "destapar-pack/historial/:id/editar", action: :edit_unpack_history, as: :edit_unpack_history
      patch "destapar-pack/historial/:id", action: :update_unpack_history, as: :update_unpack_history
      delete "destapar-pack/historial/:id", action: :destroy_unpack_history, as: :destroy_unpack_history
    end
  end
  resources :profit_margin_presets, path: "porcentajes-ganancia", only: %i[index create edit update destroy]
  resources :categorias, path: "categorias", only: %i[index create edit update destroy]
  resources :suppliers, only: %i[index show edit update] do
    collection do
      get :search_products, path: "buscar-productos"
    end
    member do
      get :local_preview, path: "local"
      patch :overwrite_product_values
    end
  end
  resources :global_products, path: "global/productos", only: %i[index new create edit update] do
    collection do
      get :search
    end
  end
  resources :global_categories, path: "global/categorias", only: %i[index create edit update destroy]
  resources :global_profit_margin_presets, path: "global/porcentajes-ganancia", only: %i[index create edit update destroy]
  resources :global_suppliers, path: "global/proveedores", only: %i[index show new create edit update] do
    member do
      patch :overwrite_product_values
    end
  end
  resources :global_supplier_products, path: "global/proveedor-productos", only: %i[edit update]
  resources :businesses, path: "negocios" do
    member do
      post :select
    end
    resources :staff_members, path: "personal"
  end
  resources :clientes do
    collection do
      get :search
    end
  end
  get "cuentas/movimientos-por-verificar", to: "bank_movement_verifications#index", as: :bank_movement_verifications
  post "cuentas/movimientos-por-verificar", to: "bank_movement_verifications#create"
  delete "cuentas/movimientos-por-verificar", to: "bank_movement_verifications#destroy_all"
  patch "cuentas/movimientos-por-verificar/cuentas", to: "bank_movement_verifications#update_target_accounts", as: :update_bank_movement_verification_accounts
  get "cuentas/movimientos-por-verificar/estado", to: "bank_movement_verifications#statuses", as: :bank_movement_verification_statuses
  patch "cuentas/movimientos-por-verificar/:import_id/verificar-origen-todos", to: "bank_movement_verifications#verify_origin_all", as: :verify_origin_all_bank_movement_verifications
  patch "cuentas/movimientos-por-verificar/:id/verificar-origen", to: "bank_movement_verifications#verify_origin", as: :verify_origin_bank_movement_verification
  resources :accounts, path: "cuentas" do
    member do
      get "movimientos/estado", action: :movement_statuses, as: :movement_statuses
      patch "movimientos/verificar-por-rango", action: :verify_movements_by_range, as: :verify_movements_by_range
      patch :set_primary
      patch :unset_primary
      post :transfer
      post :register_payment
      get "movimientos/:movement_id/editar", action: :edit_movement, as: :edit_movement
      patch "movimientos/:movement_id", action: :update_movement, as: :update_movement
      get "movimientos/:movement_id/editar-hora", action: :edit_movement_time, as: :edit_movement_time
      patch "movimientos/:movement_id/editar-hora", action: :update_movement_time, as: :update_movement_time
      patch "movimientos/:movement_id/toggle-verified", action: :toggle_movement_verified, as: :toggle_movement_verified
      delete "movimientos/:movement_id", action: :destroy_movement, as: :destroy_movement
    end
    resources :account_settlements, path: "cierres", only: %i[index show create update]
  end
  resources :expense_categories, path: "gastos/categorias", only: %i[index create edit update destroy]
  resources :expenses, path: "gastos" do
    collection do
      get :history, path: "historial"
    end
    resources :expense_payments, only: %i[new create destroy]
    post "convert_amount", to: "api/expense_payments#convert_amount", on: :member
  end
  resources :loss_recoveries, path: "recuperacion-perdidas", only: %i[index] do
    collection do
      patch :update_settings
      get :history
      post :stock_exchange, action: :create_stock_exchange
      get "intercambios/historial", action: :exchange_history, as: :exchange_history
      get :replenishments, path: "reposicion-productos"
      post :replenishments, action: :create_replenishment, path: "reposicion-productos"
      get :replenishment_history, path: "reposicion-productos/historial"
      delete "reposicion-productos/:id", action: :destroy_replenishment, as: :destroy_replenishment
      # Recovery invoices (facturar perdida)
      get "facturar-perdida", action: :new_recovery_invoice, as: :new_recovery_invoice
      post "facturar-perdida", action: :create_recovery_invoice, as: :create_recovery_invoice
      get "facturas-perdida", action: :recovery_invoices, as: :recovery_invoices
      delete "facturas-perdida/:id", action: :destroy_recovery_invoice, as: :destroy_recovery_invoice
    end
  end
  resources :debts, path: "deudas", except: %i[edit update] do
    collection do
      get :prepare_group, path: "preparar-grupo"
      post :create_cashea_user_financing, path: "cashea/financiamiento-usuario"
      get :paid_debts, path: "pagadas"
      post :create_cliente, path: "crear-cliente"
      delete :hide_paid_group, path: "ocultar-pagada"
      get :transfer_destination_clients, path: "clientes-destino-transferencia"
    end
    member do
      post :transfer_group, path: "transferir-grupo"
      get :cashea_week_rows, path: "cashea/semanas"
      get :group_rows, path: "grupo/filas"
    end
    resources :debt_payments, only: %i[new create destroy]
  end
  resources :ventas, only: %i[index create show destroy] do
    member do
      get :resumen_modal
      get :delivery_note, path: "nota-entrega"
      patch :approve_order, path: "aprobar-pedido"
      get :borrador, path: "borrador"
      delete :destroy_borrador, path: "borrador"
    end

    collection do
      get :historial
      get :venta_eliminadas, path: "borradas"
      get :requested_products
      post :requested_products, action: :create_requested_product
      patch "requested_products/:id", action: :update_requested_product, as: :update_requested_product
      patch "requested_products/:id/increment", action: :increment_requested_product, as: :increment_requested_product
      delete "requested_products/:id", action: :destroy_requested_product, as: :destroy_requested_product
      get :historial_productos, path: "historial/productos-vendidos"
      get :borradores
      get :drafts
      get :products_snapshot
      get :services_snapshot
      get :catalog_products
      get :catalog_services
      get "drafts/:id", action: :show_draft
      post "drafts/:id/lock", action: :lock_draft
      patch "drafts/:id/heartbeat", action: :heartbeat_draft
      match "drafts/:id/lock", action: :release_draft_lock, via: %i[delete post]
      post :save_draft
      patch "drafts/:id", action: :update_draft
      delete "drafts/:id", action: :destroy_draft
      post :presupuesto, path: "presupuesto"
    end
  end
  resources :inventarios, path: "inventario", only: %i[index] do
    collection do
      get :finalizadas
      get "finalizadas/:audit_id", action: :finalizada_detalle, as: :finalizada_detalle
      get :catalog_products
      get :products_snapshot
      post :start_audit
      get :current_audit
      post :audit_item
      post :mark_all_pending_exact
      delete :remove_audit_item
      patch :finalize_audit
    end
  end
  resources :cambio_efectivos, path: "cambios-efectivo", only: %i[create destroy] do
    collection do
      post :validate
      post :cashea_advance
    end
  end
  resources :cash_shifts, path: "cierres-turno", only: %i[index create show destroy] do
    member do
      patch :close
      patch :toggle_cashier
      get :active_cashier_status
    end
  end
  resources :discount_schedules, path: "descuentos-programados", only: %i[index create edit update destroy]
  resources :configurations, path: "configuracion", only: %i[index]
  resource :beer_ticket_setting, path: "configuracion/tickets-cervezas", only: %i[show update] do
    get :search_products, path: "buscar-productos"
    post :add_product, path: "agregar-producto"
    post :create_batch, path: "crear-lote"
    get "lotes/:batch_id/pdf", action: :batch_pdf, as: :batch_pdf
    delete "lotes/:batch_id", action: :destroy_batch, as: :destroy_batch
    delete "producto/:producto_id", action: :remove_product, as: :remove_product
  end
  resources :purchase_invoices, path: "facturas-compra" do
    member do
      get :intercompany_product_list, path: "intercompany/lista-productos"
    end

    collection do
      get :source_business_accounts, path: "intercompany/source-business-accounts"
      get :inventory_absorption, path: "intercompany/absorber-inventario"
      post :absorb_source_inventory, path: "intercompany/absorber-inventario"
    end
  end
  resources :managers
  resources :services do
    collection do
      get :export_excel
      get :pending_costs, path: "sale_services"
      get "sale_services/:debt_id", action: :pending_cost_detail, as: :pending_cost_detail
      get :pending_cost_rates
      get :printing_prices
      get :recarga_parameters, path: "parametros-recargas"
      patch "parametros-recargas/:id", action: :update_recarga_parameters, as: :update_recarga_parameters
      post :pay_pending_cost_line
      delete :remove_pending_cost_line_payment
    end

    member do
      patch :update_printing_prices
    end

    resources :service_managers, only: %i[new create edit update destroy]
  end
  resources :system_services
  resources :serie_tvs
  resources :generos, except: :show
  resources :plataforma_peliculas, except: :show
  resources :juegos
  resources :animes
  resources :peliculas
  root "home#index"

  resources :saime_users do
    collection do
      post :assign
    end
    resources :appointments, only: %i[index new create]
  end

  if Rails.env.development?
    get "sandbox/mercantil-c2p-search", to: "mercantil_c2p_sandbox#index", as: :sandbox_mercantil_c2p_search
    post "sandbox/mercantil-c2p-search", to: "mercantil_c2p_sandbox#create"
  end

  resources :appointments, except: %i[index new create]

  get "/dashboard", to: "dashboard#index", as: :dashboard

  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Defines the root path route ("/")
  # root "posts#index"
end
