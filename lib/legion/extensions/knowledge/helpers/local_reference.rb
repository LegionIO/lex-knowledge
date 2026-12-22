# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/knowledge/settings'
require 'legion/settings/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # In-memory lookup for approved local text. No file paths, directory
        # walkers, synthesis, embeddings or knowledge publication are involved.
        module LocalReference
          extend Legion::Settings::Helper
          extend Legion::Logging::Helper

          HEADING = /\A {0,3}\#{1,6}[ \t]+/
          CONTINUOUS_SCRIPT = /[\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}\p{Hangul}]/

          class << self
            def remote_invocable?(**)
              false
            end

            # A planner can prioritize an existing need without receiving the
            # passage, its location, or even the matching terms. The host must
            # supply a current grant again for each decision.
            def goal_support(scope:, reference:, cues:, **)
              with_log_context(__method__) do
                best = matches(scope: scope, reference: reference, cues: cues).first
                log.debug { "action=goal_support matched=#{!best.nil?}" }
                return unless best

                { document_id: best[:document_id], matched_count: best[:matched_cues].size }
              end
            end

            def matches(scope:, reference:, cues:, **)
              with_log_context(__method__) do
                unless settings[:enabled] == true
                  log.debug('action=match_reference status=skipped reason=disabled')
                  return []
                end

                # The local approval provider is optional for corpus-only installations.
                unless defined?(Legion::Apollo::Local::Reference) && reference.instance_of?(Legion::Apollo::Local::Reference) && reference.frozen?
                  log.debug('action=match_reference status=skipped reason=missing_grant')
                  return []
                end
                unless cues.is_a?(Array) && !cues.empty?
                  log.debug('action=match_reference status=skipped reason=no_cues')
                  return []
                end

                limits = settings[:local_reference]
                raise ArgumentError, 'local_reference must be a hash' unless limits.is_a?(Hash)

                limits = limits.dup
                validate_limits!(limits: limits)
                if cues.size > limits[:max_cues]
                  log.debug('action=match_reference status=skipped reason=cue_limit')
                  return []
                end

                terms = terms_for(cues: cues, max_bytes: limits[:max_cue_bytes])
                if terms.empty?
                  log.debug('action=match_reference status=skipped reason=no_terms')
                  return []
                end

                text = reference.read(scope: scope)
                unless text
                  log.debug('action=match_reference status=skipped reason=unavailable')
                  return []
                end

                results = passages(text: text, document_id: reference.id, terms: terms, limits: limits)
                log.debug { "action=match_reference status=completed passages=#{results.size}" }
                results
              end
            end

            private

            def validate_limits!(limits:)
              Legion::Extensions::Knowledge::LOCAL_REFERENCE_MAXIMUMS.each do |key, maximum|
                value = limits[key]
                minimum = key == :overlap_bytes ? 0 : 1
                next if value.is_a?(Integer) && value.between?(minimum, maximum)

                raise ArgumentError, "local_reference.#{key} must be an integer between #{minimum} and #{maximum}"
              end
              # Scrubbing an incomplete UTF-8 character can remove three bytes.
              raise ArgumentError, 'local_reference overlap must leave room for one UTF-8 character' if limits[:excerpt_bytes] - limits[:overlap_bytes] < 4
              raise ArgumentError, 'local_reference max_cue_bytes must fit in excerpt_bytes' if limits[:max_cue_bytes] > limits[:excerpt_bytes]
            end

            def passages(text:, document_id:, terms:, limits:)
              rows = []
              each_paragraph(text: text, width: limits[:excerpt_bytes]) do |paragraph, location, heading|
                best = best_match(paragraph: paragraph, location: location, heading: heading, terms: terms, limits: limits)
                next unless best

                if rows.size == limits[:max_passages]
                  weakest = rows.min_by { |item| item[:matched_cues].size }
                  next if weakest[:matched_cues].size >= best[:matched_cues].size

                  rows.delete(weakest)
                end
                id = Digest::SHA256.hexdigest([document_id, best[:line], best[:offset], best[:excerpt]].join(':'))
                rows << best.merge(id: id, document_id: document_id, gaia_private: true)
              end
              rows.sort_by { |item| [-item[:matched_cues].size, item[:line]] }
            end

            def best_match(paragraph:, location:, heading:, terms:, limits:)
              best = nil
              width = limits[:excerpt_bytes]
              each_window(paragraph: paragraph, width: width, overlap: limits[:overlap_bytes]) do |excerpt, offset, additional_lines|
                matches = matching_terms(excerpt: excerpt, terms: terms)
                next if matches.empty? || (best && best[:matched_cues].size >= matches.size)

                best = location.merge(line: location[:line] + additional_lines, offset: offset, excerpt: excerpt, matched_cues: matches)
              end
              return best unless heading && !matching_terms(excerpt: heading[:text], terms: terms).empty?

              text = heading[:text].byteslice(0, width) + paragraph.byteslice(0, width)
              excerpt = text.byteslice(0, width).scrub('').chomp
              matches = matching_terms(excerpt: excerpt, terms: terms)
              return best if matches.empty? || (best && best[:matched_cues].size >= matches.size)

              location.merge(line: heading[:line], offset: 0, excerpt: excerpt, matched_cues: matches)
            end

            def normalized(text:)
              text.encode(Encoding::UTF_8).unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
            end

            def terms_for(cues:, max_bytes:)
              cues.each_with_object({}) do |cue, terms|
                next unless cue.is_a?(String) && cue.valid_encoding?
                next unless cue.bytesize.between?(1, max_bytes)
                next unless cue.encoding == Encoding::UTF_8 || cue.ascii_only?
                next if cue.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)

                key = normalized(text: cue)
                next unless key.match?(/[\p{L}\p{N}]/)

                literal = Regexp.escape(key)
                pattern = if key.match?(CONTINUOUS_SCRIPT)
                            Regexp.new(literal)
                          else
                            /(?<![\p{L}\p{N}\p{M}])#{literal}(?![\p{L}\p{N}\p{M}])/
                          end
                terms[key] ||= [cue.dup.freeze, pattern]
              end
            end

            def matching_terms(excerpt:, terms:)
              text = normalized(text: excerpt)
              terms.values.filter_map { |cue, pattern| cue if pattern.match?(text) }
            end

            # Ordinals start at one. A heading opens a section and blank lines
            # separate paragraphs. The excerpt itself is never normalized.
            def each_paragraph(text:, width:)
              section = 0
              paragraph = 0
              first_line = nil
              header = nil
              buffer = +''
              text.each_line.with_index(1) do |line, number|
                heading = line.match?(HEADING)
                if heading || line.strip.empty?
                  if first_line
                    yield buffer, { section: section, paragraph: paragraph, line: first_line }, header
                    header = nil
                    buffer = +''
                    first_line = nil
                  end
                  unless heading
                    header[:text] << line if header && header[:text].bytesize < width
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

            def each_window(paragraph:, width:, overlap:)
              offset = 0
              line_delta = 0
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
          end
        end
      end
    end
  end
end
