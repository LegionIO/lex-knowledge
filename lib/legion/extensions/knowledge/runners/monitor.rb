# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Monitor # rubocop:disable Legion/Extension/RunnerIncludeHelpers
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          DEFAULT_EXTENSIONS = %w[.md .txt].freeze

          def resolve_monitors(**)
            monitors = Array(read_monitors_setting).dup
            legacy   = read_legacy_corpus_path

            unless legacy.to_s.strip.empty?
              path = ::File.expand_path(legacy)
              monitors << { path: path, extensions: %w[.md .txt .docx .pdf], label: 'legacy' } unless monitors.any? { |m| m[:path] == path }
            end

            monitors
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.resolve_monitors')
            []
          end

          def add_monitor(path:, extensions: nil, label: nil)
            abs_path = File.expand_path(path)
            return { success: false, error: "Path #{abs_path} does not exist or is not a directory" } unless File.directory?(abs_path)

            existing = Array(read_monitors_setting)
            return { success: false, error: "Path #{abs_path} is already registered" } if existing.any? { |m| m[:path] == abs_path }

            entry = {
              path:       abs_path,
              extensions: extensions || DEFAULT_EXTENSIONS.dup,
              label:      label || File.basename(abs_path),
              added_at:   Time.now.utc.iso8601
            }

            existing << entry
            persist_monitors(existing)

            { success: true, monitor: entry }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.add_monitor', path: path)
            { success: false, error: e.message }
          end

          def remove_monitor(identifier:)
            existing = Array(read_monitors_setting)
            found = existing.find { |m| m[:path] == identifier || m[:label] == identifier }
            return { success: false, error: "Monitor '#{identifier}' not found" } unless found

            existing.delete(found)
            persist_monitors(existing)

            { success: true, removed: found }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.remove_monitor', identifier: identifier)
            { success: false, error: e.message }
          end

          def list_monitors
            { success: true, monitors: resolve_monitors }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.list_monitors')
            { success: false, error: e.message }
          end

          def monitor_status
            monitors    = resolve_monitors
            total_files = 0

            monitors.each do |m|
              scan = Legion::Extensions::Knowledge::Helpers::Manifest.scan(**m.slice(:path, :extensions).compact)
              total_files += scan.size
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: 'knowledge.monitor.scan_monitor', path: m[:path])
              next
            end

            { success: true, total_monitors: monitors.size, total_files: total_files }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.monitor_status')
            { success: false, error: e.message }
          end

          # --- private helpers ---

          def read_monitors_setting
            monitors = Array(settings[:monitors]).filter_map do |item|
              entry = item.is_a?(String) ? { path: item } : item
              next unless entry.is_a?(Hash) && entry[:path].is_a?(String) && !entry[:path].strip.empty?

              entry.merge(path: ::File.expand_path(entry[:path]))
            end
            monitors.uniq { |entry| entry[:path] }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.read_monitors_setting')
            nil
          end
          private_class_method :read_monitors_setting

          def read_legacy_corpus_path
            settings[:corpus_path]
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.read_legacy_corpus_path')
            nil
          end
          private_class_method :read_legacy_corpus_path

          def persist_monitors(monitors)
            settings[:monitors] = monitors
            true
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.persist_monitors')
            false
          end
          private_class_method :persist_monitors
        end
      end
    end
  end
end
