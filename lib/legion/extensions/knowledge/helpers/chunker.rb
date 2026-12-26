# frozen_string_literal: true

require 'digest'
require 'legion/extensions/knowledge/helpers/corpus_receipts'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module Chunker
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def chunk(sections:, max_tokens: nil, overlap_tokens: nil, **)
            limits = settings[:chunker]
            raise ArgumentError, 'chunker must be a hash' unless limits.is_a?(Hash)

            resolved_max = max_tokens.nil? ? limits[:max_tokens] : max_tokens
            resolved_overlap = overlap_tokens.nil? ? limits[:overlap_tokens] : overlap_tokens
            chars_per_token = limits[:chars_per_token]

            raise ArgumentError, 'chunker.max_tokens must be a positive integer' unless resolved_max.is_a?(Integer) && resolved_max.positive?
            raise ArgumentError, 'chunker.overlap_tokens must be a nonnegative integer' unless resolved_overlap.is_a?(Integer) && resolved_overlap >= 0
            raise ArgumentError, 'chunker.chars_per_token must be a positive integer' unless chars_per_token.is_a?(Integer) && chars_per_token.positive?

            max_chars     = resolved_max * chars_per_token
            overlap_chars = resolved_overlap * chars_per_token

            chunks = []
            sections.each_with_index do |section, index|
              section = section.merge(section_index: index)
              chunks.concat(split_section(section: section, max_chars: max_chars, overlap_chars: overlap_chars, chars_per_token: chars_per_token))
            end
            log.debug { "action=chunk_sections sections=#{sections.size} chunks=#{chunks.size}" }
            chunks
          end

          def split_section(section:, max_chars:, overlap_chars:, chars_per_token:, **)
            paragraphs = section[:content].split(/\n\n+/)
            chunks     = []
            buffer     = ''
            chunk_idx  = 0

            paragraphs.each do |para|
              candidate = buffer.empty? ? para : "#{buffer}\n\n#{para}"

              if candidate.length <= max_chars
                buffer = candidate
              else
                unless buffer.empty?
                  chunks << build_chunk(section: section, content: buffer, index: chunk_idx, chars_per_token: chars_per_token)
                  chunk_idx += 1
                end

                if para.length > max_chars
                  para.each_char.each_slice(max_chars).with_index do |slice, i|
                    text = slice.join
                    chunks << build_chunk(section: section, content: text, index: chunk_idx + i, chars_per_token: chars_per_token)
                  end
                  chunk_idx += para.length.ceildiv(max_chars)
                  buffer = ''
                else
                  # A short paragraph can carry the previous chunk's tail only
                  # when both the separator and the new paragraph still fit.
                  keep = [overlap_chars, buffer.length, max_chars - para.length - 2].min
                  buffer = keep.positive? ? "#{buffer[-keep..]}\n\n#{para}" : para
                end
              end
            end

            chunks << build_chunk(section: section, content: buffer, index: chunk_idx, chars_per_token: chars_per_token) unless buffer.empty?
            chunks
          end
          private_class_method :split_section

          def build_chunk(section:, content:, index:, chars_per_token:, **)
            {
              content:       content,
              heading:       section[:heading],
              section_path:  section[:section_path],
              section_index: section[:section_index],
              source_info:   section[:source_info],
              source_file:   section[:source_file],
              token_count:   content.length.ceildiv(chars_per_token),
              chunk_index:   index,
              content_hash:  content_key(content: content, source: section[:source_info])
            }
          end
          private_class_method :build_chunk

          # Inline text keeps Apollo's normalized duplicate key. Indexed files
          # need the exact passage bytes for quotation and receipt verification.
          def content_key(content:, source:)
            return apollo_compatible_content_hash(content) unless source && source[:manifest_id]

            Legion::Extensions::Knowledge::Helpers::CorpusReceipts.passage_key(content: content, context: source)
          end
          private_class_method :content_key

          def apollo_compatible_content_hash(content)
            if defined?(Legion::Extensions::Apollo::Helpers::Writeback)
              Legion::Extensions::Apollo::Helpers::Writeback.content_hash(content: content)
            else
              # Fallback when apollo isn't loaded - match its MD5+normalize semantics
              # so future apollo-backed lookups still work.
              normalized = content.to_s.strip.downcase.gsub(/\s+/, ' ')
              ::Digest::MD5.hexdigest(normalized)
            end
          end
          private_class_method :apollo_compatible_content_hash
        end
      end
    end
  end
end
