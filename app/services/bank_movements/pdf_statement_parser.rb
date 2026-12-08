require "pdf/reader"

module BankMovements
  class PdfStatementParser
    DATE_REGEX = /\A\d{2}\/\d{2}\/\d{4}\b/.freeze
    AMOUNT_REGEX = /[+-]?\d{1,3}(?:\.\d{3})*,\d{2}/.freeze

    ParsedResult = Struct.new(:rows, :pages_count, keyword_init: true)

    def initialize(file_path)
      @file_path = file_path
    end

    def call
      reader = PDF::Reader.new(@file_path)
      rows = []

      reader.pages.each do |page|
        rows.concat(parse_page(page.text.to_s))
      end

      ParsedResult.new(rows: rows, pages_count: reader.page_count.to_i)
    end

    private

    def parse_page(page_text)
      parsed_rows = []
      current_row = nil

      page_text.each_line do |raw_line|
        line = normalize_line(raw_line)
        next if line.blank?
        next if ignorable_line?(line)

        if line.match?(DATE_REGEX)
          parsed_rows << current_row if valid_row?(current_row)
          current_row = parse_main_row(line)
        elsif current_row.present?
          continuation = continuation_description_fragment(line, current_row)
          next if continuation.blank?

          current_row[:description] = [current_row[:description], continuation].join(" ").squish
        end
      end

      parsed_rows << current_row if valid_row?(current_row)
      parsed_rows
    end

    def parse_main_row(line)
      columns = line.split(/\s{2,}/).map { |token| token.to_s.strip }.reject(&:blank?)
      return nil if columns.size < 6

      movement_date = parse_date(columns.first)
      return nil if movement_date.blank?

      saldo_token = columns[-1]
      haber_token = columns[-2]
      debe_token = columns[-3]
      reference_token = columns[-4]
      left_columns = columns[1..-5] || []
      operation_type = left_columns[2].to_s
      description_tokens = left_columns.drop(3)
      description_token = description_tokens.join(" ")

      return nil unless saldo_token.match?(AMOUNT_REGEX)

      debe_amount = parse_amount(debe_token)
      haber_amount = parse_amount(haber_token)
      signed_amount = signed_amount_from_columns(debe_amount, haber_amount)
      return nil if signed_amount.zero?

      description = sanitize_description(description_token)
      description = strip_operation_prefix_from_description(description, operation_type)

      {
        movement_date: movement_date,
        description: description,
        operation_type: operation_type,
        reference: sanitize_reference(reference_token),
        amount: signed_amount,
      }
    end

    def continuation_description_fragment(line, row)
      tokens = line.split(/\s{2,}/).map { |token| token.to_s.strip }.reject(&:blank?)
      raw_text = tokens.present? ? tokens.join(" ") : line.to_s
      stripped = strip_operation_prefix_from_description(raw_text, row[:operation_type])
      sanitize_description(stripped)
    end

    def prepare_line(raw_line)
      raw_line.to_s.gsub("\u00A0", " ").rstrip
    end

    def valid_row?(row)
      return false if row.blank?

      row[:movement_date].present? && row[:amount].to_d.nonzero? && row[:description].to_s.strip.present?
    end

    def normalize_line(raw_line)
      prepare_line(raw_line).strip
    end

    def ignorable_line?(line)
      normalized = I18n.transliterate(line.to_s).downcase
      return true if normalized.blank?

      header_patterns = [
        /\Afecha\b/,
        /codigo\s+transaccion/,
        /tipo\s+transaccion/,
        /tipo\s+operacion/,
        /\bdescripcion\b/,
        /\breferencia\b/,
        /\bdebe\b/,
        /\bhaber\b/,
        /\bsaldo\b/,
      ]
      return true if header_patterns.any? { |pattern| normalized.match?(pattern) }

      footer_patterns = [
        /cuenta\s+corriente/,
        /saldo\s+anterior/,
        /saldo\s+final/,
        /pagina\s+\d+/,
        /la\s+informacion\s+reflejada\s+en/,
        /este\s+reporte\s+es\s+confidencial/,
      ]
      footer_patterns.any? { |pattern| normalized.match?(pattern) }
    end

    def parse_date(token)
      Date.strptime(token.to_s.strip, "%d/%m/%Y")
    rescue ArgumentError
      nil
    end

    def parse_amount(token)
      return 0.to_d if token.blank?

      normalized_token = token.to_s.tr("−–—", "-")
      numeric = normalized_token.gsub(/[.\s]/, "").sub(",", ".")
      BigDecimal(numeric)
    rescue ArgumentError
      0.to_d
    end

    def signed_amount_from_columns(debe_amount, haber_amount)
      return -debe_amount.abs if debe_amount.to_d.nonzero?
      return haber_amount.abs if haber_amount.to_d.nonzero?

      0.to_d
    end

    def sanitize_reference(token)
      token.to_s.gsub(/[^0-9A-Za-z\-]/, "").presence
    end

    def sanitize_description(token)
      token.to_s.squish
    end

    def strip_operation_prefix_from_description(text, operation_type)
      cleaned = text.to_s.squish
      return cleaned if cleaned.blank?

      operation_tokens = operation_type.to_s.split(/\s+/).map { |token| normalize_word(token) }.reject(&:blank?)
      return cleaned if operation_tokens.blank?

      words = cleaned.split(/\s+/)
      while words.any? && operation_tokens.include?(normalize_word(words.first))
        words.shift
      end

      words.join(" ").squish
    end

    def normalize_word(token)
      I18n.transliterate(token.to_s).downcase.gsub(/[^a-z0-9]/, "")
    end
  end
end