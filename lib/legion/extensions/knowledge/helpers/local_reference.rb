# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # In-memory lookup for approved local text. No file paths, directory
        # walkers, synthesis, embeddings or knowledge publication are involved.
        class LocalReference
          MAX_CUES = 8
          MAX_CUE_BYTES = 120
          MAX_PASSAGES = 24
          EXCERPT_BYTES = 480
          OVERLAP = 128
          HEADING = /\A {0,3}\#{1,6}[ \t]+/
          CONTINUOUS_SCRIPT = /[\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}\p{Hangul}]/

          def self.matches(scope:, reference:, cues:, **)
            # The local approval provider is optional for corpus-only installations.
            return [] unless defined?(Legion::Apollo::Local::Reference)
            return [] unless reference.instance_of?(Legion::Apollo::Local::Reference) && reference.frozen?
            return [] unless cues.is_a?(Array) && cues.size.between?(1, Legion::Extensions::Knowledge::Helpers::LocalReference::MAX_CUES)

            text = reference.read(scope: scope)
            return [] unless text

            new(document_id: reference.id, cues: cues).passages(text: text)
          end

          def initialize(document_id:, cues:, **)
            @document_id = document_id
            @terms = terms_for(cues: cues)
            @matches = []
          end
          private_class_method :new

          def passages(text:, **)
            return [] if @terms.empty?

            each_paragraph(text: text) do |paragraph, location, heading|
              each_window(paragraph: paragraph) do |excerpt, offset, additional_lines|
                matches = matching_terms(excerpt: excerpt)
                next if matches.empty?

                record(excerpt: excerpt, matches: matches, location: location.merge(line: location[:line] + additional_lines, offset: offset))
              end
              next unless heading && !matching_terms(excerpt: heading[:text]).empty?

              record_heading(heading: heading, paragraph: paragraph, location: location)
            end
            @matches.sort_by { |item| [-item[:matched_cues].size, item[:line]] }
          end

          private

          def normalized(text:)
            text.encode(Encoding::UTF_8).unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
          end

          def terms_for(cues:)
            cues.each_with_object({}) do |cue, terms|
              next unless cue.is_a?(String) && cue.valid_encoding?
              next unless cue.bytesize.between?(1, Legion::Extensions::Knowledge::Helpers::LocalReference::MAX_CUE_BYTES)
              next unless cue.encoding == Encoding::UTF_8 || cue.ascii_only?
              next if cue.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)

              key = normalized(text: cue)
              next unless key.match?(/[\p{L}\p{N}]/)

              literal = Regexp.escape(key)
              pattern = if key.match?(Legion::Extensions::Knowledge::Helpers::LocalReference::CONTINUOUS_SCRIPT)
                          Regexp.new(literal)
                        else
                          /(?<![\p{L}\p{N}\p{M}])#{literal}(?![\p{L}\p{N}\p{M}])/
                        end
              terms[key] ||= [cue.dup.freeze, pattern]
            end
          end

          def matching_terms(excerpt:)
            text = normalized(text: excerpt)
            @terms.values.filter_map { |cue, pattern| cue if pattern.match?(text) }
          end

          # Ordinals start at one. A heading opens a section and blank lines
          # separate paragraphs. The excerpt itself is never normalized.
          def each_paragraph(text:)
            section = 0
            paragraph = 0
            first_line = nil
            header = nil
            buffer = +''
            text.each_line.with_index(1) do |line, number|
              heading = line.match?(Legion::Extensions::Knowledge::Helpers::LocalReference::HEADING)
              if heading || line.strip.empty?
                if first_line
                  yield buffer, { section: section, paragraph: paragraph, line: first_line }, header
                  header = nil
                  buffer = +''
                  first_line = nil
                end
                unless heading
                  header[:text] << line if header && header[:text].bytesize < Legion::Extensions::Knowledge::Helpers::LocalReference::EXCERPT_BYTES
                  next
                end

                header = { text: line.dup, line: number }
                section += 1
                paragraph = 0
                next
              end
              unless first_line
                section = 1 if section.zero?
                paragraph += 1
                first_line = number
              end
              buffer << line
            end
            yield buffer, { section: section, paragraph: paragraph, line: first_line }, header if first_line
          end

          def record_heading(heading:, paragraph:, location:)
            limit = Legion::Extensions::Knowledge::Helpers::LocalReference::EXCERPT_BYTES
            text = heading[:text].byteslice(0, limit) + paragraph.byteslice(0, limit)
            excerpt = text.byteslice(0, limit).scrub('').chomp
            matches = matching_terms(excerpt: excerpt)
            record(excerpt: excerpt, matches: matches, location: location.merge(line: heading[:line], offset: 0)) unless matches.empty?
          end

          def each_window(paragraph:)
            offset = 0
            line_delta = 0
            width = Legion::Extensions::Knowledge::Helpers::LocalReference::EXCERPT_BYTES
            overlap = Legion::Extensions::Knowledge::Helpers::LocalReference::OVERLAP
            remaining = paragraph.bytesize
            while remaining.positive?
              excerpt = paragraph.byteslice(offset, width).scrub('')
              yield excerpt.chomp, offset, line_delta
              break if excerpt.bytesize == remaining

              # A UTF-8 codepoint has at most three continuation bytes.
              step = excerpt.bytesize - overlap
              3.times do
                break unless (paragraph.getbyte(offset + step) & 0xC0) == 0x80

                step += 1
              end
              line_delta += paragraph.byteslice(offset, step).count("\n")
              offset += step
              remaining -= step
            end
          end

          def record(excerpt:, matches:, location:)
            if @matches.size == Legion::Extensions::Knowledge::Helpers::LocalReference::MAX_PASSAGES
              weakest = @matches.min_by { |item| item[:matched_cues].size }
            end
            return if weakest && weakest[:matched_cues].size >= matches.size

            id = Digest::SHA256.hexdigest([@document_id, location[:line], location[:offset], excerpt].join(':'))
            entry = location.merge(id: id, document_id: @document_id, excerpt: excerpt, matched_cues: matches, gaia_private: true)
            previous = @matches.index do |item|
              item[:section] == entry[:section] && item[:paragraph] == entry[:paragraph]
            end
            if previous
              @matches[previous] = entry if @matches[previous][:matched_cues].size < matches.size
            else
              @matches.delete(weakest) if weakest
              @matches << entry
            end
          end
        end
      end
    end
  end
end
