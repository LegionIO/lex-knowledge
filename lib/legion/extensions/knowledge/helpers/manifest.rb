# frozen_string_literal: true

require 'digest'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module Manifest
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          MATCH_FLAGS = ::File::FNM_PATHNAME | ::File::FNM_CASEFOLD
          private_constant :MATCH_FLAGS

          module_function

          def scan(path:, extensions: nil, exclude: [], expected_root: nil, page: nil, **, &progress)
            results = []
            filters = scan_filters(path: path, extensions: extensions, exclude: exclude)
            filters[:page] = page
            unless page&.reviewing?
              walk(entry: path, filters:, strict: !expected_root.nil?, progress:) do |file|
                results << build_entry(file)
                page&.hashed!
              end
            end
            log.debug { "action=walk_corpus files=#{results.size} strict=#{!expected_root.nil?}" }
            return results unless expected_root

            raise IOError, 'corpus root changed during scan' unless expected_root == root_key(path: path)

            results.each { |entry| entry[:root_key] = expected_root }
          end

          # Include new files the watcher has not visited. Only an ingest or
          # comparison needs to open the files and hash their contents.
          def count_files(path:, extensions: nil, exclude: [], **)
            filters = scan_filters(path:, extensions:, exclude:)
            count = 0
            walk(entry: path, filters:, strict: false) { |_file, stat| count += 1 if stat.readable? }
            count
          end

          # An empty mount point and the directory normally mounted on it
          # must never be interpreted as the same corpus.
          def root_key(path:, **)
            stat = ::File.lstat(path)
            raise IOError, 'corpus root unavailable' unless stat.directory? && stat.readable? && stat.executable?

            ::Digest::SHA256.hexdigest([stat.dev, stat.ino].join(':'))
          end

          # A filter change, an alias or an unreadable parent is not proof of
          # removal. Recheck the first missing component in its parent.
          def removed?(root:, file:, expected_root:, **)
            return false unless expected_root && expected_root == root_key(path: root)
            return false unless file.is_a?(String) && ::File.expand_path(file) == file

            prefix = ::File.join(::File.expand_path(root), '')
            return false unless file.start_with?(prefix)

            filters = scan_filters(path: root, **)
            return false unless filters[:extensions].include?(::File.extname(file).downcase)

            parts = file.delete_prefix(prefix).split(::File::SEPARATOR)
            return false if parts.each_index.any? { |index| excluded?(relative: parts[0..index].join('/'), filters: filters) }

            directory = root
            parts.each do |part|
              entry = ::File.join(directory, part)
              return false if part.start_with?('.') || ::File.symlink?(entry)
              return !::Dir.each_child(directory).include?(part) unless ::File.exist?(entry)
              return false unless ::File.directory?(entry)

              directory = entry
            end
            false
          end

          # Health and reindex operations can supply only a path. Keep the same
          # monitor limits when the actor's full configuration is absent.
          def scan_filters(path:, extensions: nil, exclude: [], **)
            root = ::File.expand_path(path)
            monitor = Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.find { |item| item[:path] == root } || {}
            types = [extensions, monitor[:extensions]].compact.uniq
            types << settings[:scan_extensions] if types.empty?
            suffixes = types.map { |list| list.map { |ext| ".#{ext.to_s.strip.delete_prefix('.').downcase}" } }.reduce(:&)
            configured = monitor.fetch(:exclude, [])
            unless valid_patterns?(list: configured) && valid_patterns?(list: exclude)
              raise ArgumentError, 'monitor exclude must be an array of relative patterns'
            end

            paths, names = (configured | exclude).partition { |pattern| pattern.include?('/') }
            { prefix: ::File.join(path, ''), extensions: suffixes, names: names, paths: paths.map { |pattern| pattern.delete_suffix('/**') } }
          end
          private_class_method :scan_filters

          def valid_patterns?(list:, **)
            list.is_a?(Array) && list.all? do |pattern|
              pattern.is_a?(String) && pattern.valid_encoding? && !pattern.strip.empty? && !pattern.include?("\0") &&
                pattern.split('/', -1).none? { |part| part.empty? || part == '.' || part == '..' }
            end
          end
          private_class_method :valid_patterns?

          def excluded?(relative:, filters:, **)
            return false if filters[:names].empty? && filters[:paths].empty?

            name = ::File.basename(relative)
            filters[:names].any? { |pattern| ::File.fnmatch?(pattern, name, MATCH_FLAGS) } ||
              filters[:paths].any? { |pattern| ::File.fnmatch?(pattern, relative, MATCH_FLAGS) }
          end
          private_class_method :excluded?

          def eligible_file?(path:, extensions:, stat: nil, **)
            suffix = ::File.extname(path).downcase
            return false unless extensions.include?(suffix)
            # Word writes a non-document owner file beside an open document.
            return false if suffix == '.docx' && ::File.basename(path).start_with?('~$')

            stat ||= ::File.lstat(path)
            stat.file? && stat.nlink == 1
          end
          private_class_method :eligible_file?

          def ignored?(path:, filters:, **)
            return true if ::File.basename(path).start_with?('.')

            path.start_with?(filters[:prefix]) && excluded?(relative: path.delete_prefix(filters[:prefix]), filters: filters)
          end
          private_class_method :ignored?

          def walk(entry:, filters:, strict:, progress: nil, &visit)
            progress&.call
            return if ignored?(path: entry, filters: filters)

            stat = ::File.lstat(entry)
            return if stat.symlink?

            if stat.directory?
              each_child(directory: entry, filters:) do |child|
                walk(entry: child, filters:, strict:, progress:, &visit)
              end
            elsif eligible_file?(path: entry, extensions: filters[:extensions], stat:)
              progress&.call(:hash)
              return if progress && !eligible_file?(path: entry, extensions: filters[:extensions])

              yield(entry, stat)
            end
          rescue Errno::EPERM, Errno::EACCES, Errno::ELOOP, Errno::ENOENT, Errno::ENOTDIR => e
            raise if strict && (!filters[:page] || !entry.start_with?(filters[:prefix]))

            filters[:page]&.unavailable!
            handle_exception(e, level: :warn, operation: 'knowledge.manifest.walk')
          end
          private_class_method :walk

          def each_child(directory:, filters:, **, &)
            page = filters[:page]
            return page.each_child(directory: directory, extensions: filters[:extensions], &) if page

            ::Dir.children(directory).each { |name| yield ::File.join(directory, name) }
          end
          private_class_method :each_child

          def diff(current:, previous:, **)
            current_map  = current.to_h { |e| [e[:path], e[:sha256]] }
            previous_map = previous.to_h { |e| [e[:path], e[:sha256]] }

            added   = current_map.keys - previous_map.keys
            removed = previous_map.keys - current_map.keys
            changed = current_map.keys.select do |p|
              previous_map.key?(p) && previous_map[p] != current_map[p]
            end

            { added: added, changed: changed, removed: removed }
          end

          def build_entry(path)
            {
              path:   path,
              size:   ::File.size(path),
              mtime:  ::File.mtime(path),
              sha256: ::Digest::SHA256.file(path).hexdigest
            }
          end
          private_class_method :build_entry
        end
      end
    end
  end
end
