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
      layout = detect_table_layout(page_text)
      parsed_rows = []
      current_row = nil

      page_text.each_line do |raw_line|
        prepared_line = prepare_line(raw_line)
        line = normalize_line(raw_line)
        next if line.blank?
        next if ignorable_line?(line)

        if line.match?(DATE_REGEX)
          parsed_rows << current_row if valid_row?(current_row)
          current_row = parse_main_row(line, prepared_line: prepared_line, layout: layout)
        elsif current_row.present?
          continuation = description_fragment_from_columns(prepared_line, layout)
          continuation = sanitize_description(line) if continuation.blank? && layout.blank?
          next if continuation.blank?

          current_row[:description] = [current_row[:description], continuation].join(" ").squish
        end
      end

      parsed_rows << current_row if valid_row?(current_row)
      parsed_rows
    end

    def parse_main_row(line, prepared_line:, layout: nil)
      columns = line.split(/\s{2,}/).map { |token| token.to_s.strip }.reject(&:blank?)
      return nil if columns.size < 6

      movement_date = parse_date(columns.first)
      return nil if movement_date.blank?

      saldo_token = columns[-1]
      haber_token = columns[-2]
      debe_token = columns[-3]
      reference_token = columns[-4]
      left_columns = columns[1..-5] || []
      description_tokens = left_columns.drop(3)
      description_token = description_tokens.join(" ")

      return nil unless saldo_token.match?(AMOUNT_REGEX)

      debe_amount = parse_amount(debe_token)
      haber_amount = parse_amount(haber_token)
      signed_amount = signed_amount_from_columns(debe_amount, haber_amount)
      return nil if signed_amount.zero?

      description = if layout.present?
                      description_fragment_from_columns(prepared_line, layout)
                    else
                      sanitize_description(description_token)
                    end

      {
        movement_date: movement_date,
        description: description,
        reference: sanitize_reference(reference_token),
        amount: signed_amount,
      }
    end

    def detect_table_layout(page_text)
      page_text.each_line do |raw_line|
        prepared_line = prepare_line(raw_line)
        normalized = normalize_line(prepared_line)
        next if normalized.blank?

        normalized_ascii = I18n.transliterate(normalized).downcase
        next unless normalized_ascii.include?("tipo operacion") && normalized_ascii.include?("descripcion") && normalized_ascii.include?("referencia")

        description_start = prepared_line.index(/Descripci[oó]n/i)
        reference_start = prepared_line.index(/Referencia/i)
        next if description_start.blank? || reference_start.blank? || reference_start <= description_start

        return {
          description_start: description_start,
          reference_start: reference_start,
        }
      end

      nil
    end

    def description_fragment_from_columns(prepared_line, layout)
      return nil if layout.blank?

      description_start = layout[:description_start].to_i
      reference_start = layout[:reference_start].to_i
      return nil if description_start.negative? || reference_start <= description_start
      return nil if prepared_line.length <= description_start

      segment = prepared_line[description_start...reference_start].to_s
      sanitize_description(segment)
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
      cleaned = token.to_s
                     .gsub(/\ATELF\.?:?/i, "")
                     .gsub(/\bPAGOMOVIL\w*\b/i, "")
                     .strip

      cleaned.squish
    end
  end
end