# frozen_string_literal: true

require 'legion/extensions/knowledge/helpers/corpus_identity'

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Monitor
          include Legion::Extensions::Helpers::Lex
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def resolve_monitors(request_identity: PROCESS_CALL, **)
            return [] unless Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)

            monitors = normalize_monitors(monitors: settings[:monitors])
            path = settings[:corpus_path]
            return monitors if path.to_s.strip.empty?

            path = ::File.expand_path(path)
            monitors << { path: path, extensions: settings[:scan_extensions], label: 'legacy' } unless monitors.any? { |item| item[:path] == path }
            monitors
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.resolve_monitors')
            []
          end

          def add_monitor(path:, extensions: nil, label: nil, request_identity: PROCESS_CALL, **)
            return { success: false, error: :disabled } unless settings[:enabled] == true

            authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
            return { success: false, error: 'identity_required' } unless authorized

            abs_path = ::File.expand_path(path)
            return { success: false, error: "Path #{abs_path} does not exist or is not a directory" } unless ::File.directory?(abs_path)

            existing = normalize_monitors(monitors: settings[:monitors])
            return { success: false, error: "Path #{abs_path} is already registered" } if existing.any? { |m| m[:path] == abs_path }

            entry = {
              path:       abs_path,
              extensions: extensions.nil? ? settings[:monitor_extensions].dup : extensions,
              label:      label || ::File.basename(abs_path),
              added_at:   Time.now.utc.iso8601
            }

            settings[:monitors] = existing + [entry]
            { success: true, monitor: entry }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.add_monitor', path: path)
            { success: false, error: e.message }
          end

          def remove_monitor(identifier:, request_identity: PROCESS_CALL, **)
            authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
            return { success: false, error: 'identity_required' } unless authorized

            existing = normalize_monitors(monitors: settings[:monitors])
            found = existing.find { |m| m[:path] == identifier || m[:label] == identifier }
            return { success: false, error: "Monitor '#{identifier}' not found" } unless found

            settings[:monitors] = existing - [found]
            { success: true, removed: found }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'knowledge.monitor.remove_monitor', identifier: identifier)
            { success: false, error: e.message }
          end

          def list_monitors(request_identity: PROCESS_CALL, **)
            authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
            return { success: false, error: 'identity_required' } unless authorized

            { success: true, monitors: resolve_monitors }
          end

          def monitor_status(request_identity: PROCESS_CALL, **)
            authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
            return { success: false, error: 'identity_required' } unless authorized

            monitors = resolve_monitors
            return { success: true, total_monitors: 0, total_files: 0 } if monitors.empty?

            return { success: false, error: :disabled, total_monitors: monitors.size, total_files: 0 } unless settings[:enabled] == true

            total_files = 0
            monitors.each do |monitor|
              scan = Legion::Extensions::Knowledge::Helpers::Manifest.scan(**monitor.slice(:path, :extensions).compact)
              total_files += scan.size
            rescue IOError, SystemCallError => e
              handle_exception(e, level: :warn, operation: 'knowledge.monitor.scan_monitor', path: monitor[:path])
            end
            { success: true, total_monitors: monitors.size, total_files: total_files }
          end

          def normalize_monitors(monitors:, **)
            entries = Array(monitors).filter_map do |item|
              entry = item.is_a?(String) ? { path: item } : item
              next unless entry.is_a?(Hash) && entry[:path].is_a?(String) && !entry[:path].strip.empty?

              entry.merge(path: ::File.expand_path(entry[:path]))
            end
            entries.uniq { |entry| entry[:path] }
          end
          private_class_method :normalize_monitors
        end
      end
    end
  end
end
