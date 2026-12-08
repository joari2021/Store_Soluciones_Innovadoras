require "roo"

module BankMovements
  class ExcelStatementParser
    FOOTER_REGEX = /(la\s+informacion\s+reflejada\s+en|este\s+reporte\s+es\s+confidencial)/i.freeze

    ParsedResult = Struct.new(:rows, :pages_count, keyword_init: true)

    def initialize(file_path)
      @file_path = file_path
    end

    def call
      workbook = Roo::Spreadsheet.open(@file_path)
      rows = []
      sheets_count = workbook.sheets.size

      workbook.sheets.each do |sheet_name|
        sheet = workbook.sheet(sheet_name)
        rows.concat(parse_sheet(sheet))
      end

      ParsedResult.new(rows: rows, pages_count: sheets_count)
    end

    private

    def parse_sheet(sheet)
      return [] if sheet.last_row.blank?

      header_row_index, column_map = detect_header_and_columns(sheet)
      return [] if header_row_index.blank? || column_map.blank?

      parsed_rows = []
      current_row = nil

      (header_row_index + 1).upto(sheet.last_row) do |row_idx|
        raw_row = Array(sheet.row(row_idx))
        date_value = raw_row[column_map[:date]]
        description_value = raw_row[column_map[:description]]
        reference_value = raw_row[column_map[:reference]]
        debe_value = raw_row[column_map[:debe]]
        haber_value = raw_row[column_map[:haber]]

        description = normalize_text(description_value)
        reference = sanitize_reference(reference_value)

        if date_value.present?
          parsed_rows << current_row if valid_row?(current_row)

          movement_date = parse_date(date_value)
          signed_amount = signed_amount_from_columns(debe_value, haber_value)
          current_row = {
            movement_date: movement_date,
            description: description,
            reference: reference,
            amount: signed_amount,
          }
        elsif current_row.present?
          continuation = normalize_text(description_value)
          next if continuation.blank? || continuation.match?(FOOTER_REGEX)

          current_row[:description] = [current_row[:description], continuation].join(" ").squish
        end
      end

      parsed_rows << current_row if valid_row?(current_row)
      parsed_rows
    end

    def detect_header_and_columns(sheet)
      max_scan = [sheet.last_row.to_i, 40].min

      1.upto(max_scan) do |row_idx|
        row = Array(sheet.row(row_idx))
        normalized = row.map { |cell| normalize_header(cell) }

        map = {
          date: find_header_index(normalized, ["fecha"]),
          description: find_header_index(normalized, ["descripcion"]),
          reference: find_header_index(normalized, ["referencia"]),
          debe: find_header_index(normalized, ["debe"]),
          haber: find_header_index(normalized, ["haber"]),
        }

        next if map.values.any?(&:nil?)

        return [row_idx, map]
      end

      [nil, nil]
    end

    def find_header_index(normalized_headers, candidates)
      normalized_headers.each_with_index do |header, idx|
        return idx if candidates.any? { |candidate| header.include?(candidate) }
      end

      nil
    end

    def normalize_header(value)
      I18n.transliterate(value.to_s).downcase.gsub(/[^a-z0-9\s]/, " ").squish
    end

    def normalize_text(value)
      text = value.to_s.squish
      return "" if text.blank?
      return "" if text.match?(FOOTER_REGEX)

      text
    end

    def sanitize_reference(value)
      value.to_s.gsub(/[^0-9A-Za-z\-]/, "").presence
    end

    def parse_date(value)
      case value
      when Date
        return swap_day_month(value)
      when Time, DateTime
        return swap_day_month(value.to_date)
      when Numeric
        # Excel date serial (1900 system). Roo usually normalizes dates,
        # but this fallback avoids day/month swaps when a numeric serial leaks through.
        return swap_day_month(Date.new(1899, 12, 30) + value.to_i)
      end

      raw = value.to_s.strip
      return nil if raw.blank?

      return Date.strptime(raw.tr("-", "/"), "%d/%m/%Y") if raw.match?(%r{\A\d{1,2}[/-]\d{1,2}[/-]\d{4}\z})
      return Date.iso8601(raw) if raw.match?(%r{\A\d{4}-\d{2}-\d{2}\z})

      Date.parse(raw)
    rescue ArgumentError
      nil
    end

    def swap_day_month(date)
      Date.new(date.year, date.day, date.month)
    rescue ArgumentError
      date
    end

    def parse_amount(value)
      case value
      when Numeric
        BigDecimal(value.to_s)
      else
        token = value.to_s.strip
        return 0.to_d if token.blank?

        normalized = token.tr("−–—", "-")
        normalized = normalized.gsub(/\s/, "")
        if normalized.include?(",")
          normalized = normalized.gsub(".", "").tr(",", ".")
        end
        BigDecimal(normalized)
      end
    rescue ArgumentError
      0.to_d
    end

    def signed_amount_from_columns(debe_value, haber_value)
      debe_amount = parse_amount(debe_value)
      haber_amount = parse_amount(haber_value)

      return -debe_amount.abs if debe_amount.nonzero?
      return haber_amount.abs if haber_amount.nonzero?

      0.to_d
    end

    def valid_row?(row)
      return false if row.blank?

      row[:movement_date].present? && row[:amount].to_d.nonzero? && row[:description].to_s.strip.present?
    end
  end
end
