# frozen_string_literal: true

require 'digest/sha2'
require 'legion/data'
require 'legion/data/extract/handlers/docx'
require 'legion/data/extract/handlers/pdf'
require 'legion/extensions/knowledge/helpers/approval_file'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module Parser
          extend Legion::Logging::Helper

          module_function

          # An explicit import fingerprints just this one regular file, using
          # the same restrictions as extraction. It never lists its directory.
          def file_entry(file_path:, **)
            return unless %w[.md .txt .docx .pdf].include?(::File.extname(file_path).downcase)
            return if restricted_source?(file_path: file_path)

            ::File.open(file_path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK) do |input|
              stat = input.stat
              next unless stat.file? && stat.nlink == 1

              digest = ::Digest::SHA256.new
              while (block = input.read(65_536))
                digest << block
              end
              { path: file_path, sha256: digest.hexdigest, size: stat.size, mtime: stat.mtime }
            end
          end

          def parse(file_path:, **)
            if restricted_source?(file_path: file_path)
              log.debug('action=parse_document status=skipped reason=restricted_source')
              return [{ error: 'unsupported source' }]
            end

            ext = ::File.extname(file_path).downcase

            sections = case ext
                       when '.md'
                         parse_markdown(file_path: file_path)
                       when '.txt'
                         parse_text(file_path: file_path)
                       when '.pdf', '.docx'
                         extract_via_data(file_path: file_path)
                       else
                         [{ error: 'unsupported format', source_file: file_path }]
                       end
            log.debug { "action=parse_document status=#{sections.first&.key?(:error) ? :failed : :parsed} sections=#{sections.size}" }
            sections
          end

          def parse_markdown(file_path:, **)
            content = read_document(file_path: file_path)
            return [{ error: 'unsupported source' }] unless content
            return [{ error: 'invalid_utf8' }] unless content.valid_encoding?

            sections        = []
            current_heading = ::File.basename(file_path, '.*')
            current_lines   = []
            heading_stack   = {}

            content.each_line do |line|
              level = heading_level(line)
              if level
                flush_section(sections, current_heading, build_section_path(heading_stack), current_lines, file_path)
                title = line.sub(/^#+\s*/, '').chomp
                heading_stack.delete_if { |d, _| d >= level }
                heading_stack[level] = title
                current_heading = title
                current_lines   = []
              else
                current_lines << line
              end
            end

            flush_section(sections, current_heading, build_section_path(heading_stack), current_lines, file_path)

            sections.empty? ? [{ heading: ::File.basename(file_path, '.*'), section_path: [], content: content.strip, source_file: file_path }] : sections
          end

          def extract_via_data(file_path:, **)
            return [{ error: 'unsupported source' }] if restricted_source?(file_path: file_path)

            result = ::Legion::Data::Extract.extract(file_path, type: :auto)
            return [{ error: 'extraction_failed', source_file: file_path, detail: result }] unless result.is_a?(Hash) && result[:text]

            heading = ::File.basename(file_path, '.*')
            [{ heading: heading, section_path: [], content: result[:text].strip, source_file: file_path }]
          rescue IOError, SystemCallError, EncodingError => e
            handle_exception(e, level: :warn, operation: 'knowledge.parser.extract_via_data', file_path: file_path)
            [{ error: 'extraction_failed', source_file: file_path, detail: e.message }]
          end

          def parse_text(file_path:, **)
            content = read_document(file_path: file_path)
            return [{ error: 'unsupported source' }] unless content
            return [{ error: 'invalid_utf8' }] unless content.valid_encoding?

            heading = ::File.basename(file_path, '.*')

            [{ heading: heading, section_path: [], content: content.strip, source_file: file_path }]
          end

          def restricted_source?(file_path:, **)
            return true if ::File.symlink?(file_path)
            return false unless ::File.exist?(file_path)

            stat = ::File.lstat(file_path)
            !stat.file? || stat.nlink != 1 || ::File.basename(::File.dirname(::File.realpath(file_path))) == Legion::Extensions::Knowledge::Helpers::ApprovalFile::DIRECTORY
          end
          private_class_method :restricted_source?

          def read_document(file_path:, **)
            return if restricted_source?(file_path: file_path)

            ::File.open(file_path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK, encoding: 'UTF-8') do |file|
              file.read if file.stat.file? && file.stat.nlink == 1
            end
          end
          private_class_method :read_document

          def flush_section(sections, heading, section_path, lines, file_path)
            content = lines.join.strip
            return if content.empty?

            sections << {
              heading:      heading,
              section_path: section_path.dup,
              content:      content,
              source_file:  file_path
            }
          end
          private_class_method :flush_section

          def heading_level(line)
            m = line.match(/^(\#{1,6})\s/)
            m ? m[1].length : nil
          end
          private_class_method :heading_level

          def build_section_path(stack)
            stack.sort.map { |_, title| title }
          end
          private_class_method :build_section_path
        end
      end
    end
  end
end
