# Timeout de rack-timeout desactivado por defecto.
# Solo se habilita si ENABLE_RACK_TIMEOUT=1.
if Rails.env.production?
  rack_timeout_enabled = ActiveModel::Type::Boolean.new.cast(ENV.fetch('ENABLE_RACK_TIMEOUT', 'false'))

  if rack_timeout_enabled
    ENV['RACK_TIMEOUT_SERVICE_TIMEOUT'] ||= '20'
    ENV['RACK_TIMEOUT_WAIT_TIMEOUT'] ||= '10'
  else
    # Evita cortes artificiales de requests largos en grupos grandes de deudas.
    ENV['RACK_TIMEOUT_SERVICE_TIMEOUT'] = '0'
    ENV['RACK_TIMEOUT_WAIT_TIMEOUT'] = '0'

    Rails.application.config.middleware.delete(Rack::Timeout) if defined?(Rack::Timeout)
  end
end
