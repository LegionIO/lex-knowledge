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

          def resolve_monitors(request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            unless Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              log.warn('action=resolve_monitors status=skipped reason=identity_required')
              return []
            end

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

          def add_monitor(path:, extensions: nil, label: nil, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=add_monitor status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end

              authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              unless authorized
                log.warn('action=add_monitor status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              abs_path = ::File.expand_path(path)
              unless ::File.directory?(abs_path)
                log.debug('action=add_monitor status=skipped reason=missing_directory')
                return { success: false, error: "Path #{abs_path} does not exist or is not a directory" }
              end

              existing = normalize_monitors(monitors: settings[:monitors])
              if existing.any? { |m| m[:path] == abs_path }
                log.debug('action=add_monitor status=skipped reason=duplicate')
                return { success: false, error: "Path #{abs_path} is already registered" }
              end

              entry = {
                path:       abs_path,
                extensions: extensions.nil? ? settings[:monitor_extensions].dup : extensions,
                label:      label || ::File.basename(abs_path),
                added_at:   Time.now.utc.iso8601
              }

              settings[:monitors] = existing + [entry]
              log.info { "action=add_monitor status=completed monitors=#{existing.size + 1}" }
              { success: true, monitor: entry }
            rescue IOError, SystemCallError => e
              handle_exception(e, level: :warn, operation: 'knowledge.monitor.add_monitor', path: path)
              { success: false, error: e.message }
            end
          end

          def remove_monitor(identifier:, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              unless authorized
                log.warn('action=remove_monitor status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              existing = normalize_monitors(monitors: settings[:monitors])
              found = existing.find { |m| m[:path] == identifier || m[:label] == identifier }
              unless found
                log.debug('action=remove_monitor status=skipped reason=not_found')
                return { success: false, error: "Monitor '#{identifier}' not found" }
              end

              settings[:monitors] = existing - [found]
              log.info { "action=remove_monitor status=completed monitors=#{existing.size - 1}" }
              { success: true, removed: found }
            rescue IOError, SystemCallError => e
              handle_exception(e, level: :warn, operation: 'knowledge.monitor.remove_monitor', identifier: identifier)
              { success: false, error: e.message }
            end
          end

          def list_monitors(request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              unless authorized
                log.warn('action=list_monitors status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              monitors = resolve_monitors
              log.debug { "action=list_monitors status=completed monitors=#{monitors.size}" }
              { success: true, monitors: monitors }
            end
          end

          def monitor_status(request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              unless authorized
                log.warn('action=monitor_status status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              monitors = resolve_monitors
              if monitors.empty?
                log.debug('action=monitor_status status=idle monitors=0')
                return { success: true, total_monitors: 0, total_files: 0 }
              end

              unless settings[:enabled] == true
                log.debug('action=monitor_status status=skipped reason=disabled')
                return { success: false, error: :disabled, total_monitors: monitors.size, total_files: 0 }
              end

              total_files = 0
              failed = 0
              monitors.each do |monitor|
                total_files += Legion::Extensions::Knowledge::Helpers::Manifest.count_files(**monitor.slice(:path, :extensions, :exclude))
              rescue IOError, SystemCallError => e
                failed += 1
                handle_exception(e, level: :warn, operation: 'knowledge.monitor.scan_monitor', path: monitor[:path])
              end
              log.debug { "action=monitor_status monitors=#{monitors.size} failed=#{failed} files=#{total_files}" }
              { success: true, total_monitors: monitors.size, total_files: total_files }
            end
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
