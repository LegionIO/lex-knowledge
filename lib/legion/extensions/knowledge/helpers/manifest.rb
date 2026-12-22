# frozen_string_literal: true

require 'digest'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module Manifest
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def scan(path:, extensions: settings[:scan_extensions], expected_root: nil, **, &)
            results = []
            suffixes = extensions.map { |extension| ".#{extension.to_s.strip.delete_prefix('.').downcase}" }
            walk(path, suffixes, results, strict: !expected_root.nil?, &)
            log.debug { "action=walk_corpus files=#{results.size} strict=#{!expected_root.nil?}" }
            return results unless expected_root

            raise IOError, 'corpus root changed during scan' unless expected_root == root_key(path: path)

            results.each { |entry| entry[:root_key] = expected_root }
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

            directory = root
            file.delete_prefix(prefix).split(::File::SEPARATOR).each do |part|
              entry = ::File.join(directory, part)
              return false if part.start_with?('.') || ::File.symlink?(entry)
              return !::Dir.each_child(directory).include?(part) unless ::File.exist?(entry)
              return false unless ::File.directory?(entry)

              directory = entry
            end
            false
          end

          def walk(entry, extensions, results, strict:, &)
            yield if block_given?
            basename = ::File.basename(entry)
            return if basename.start_with?('.') || ::File.symlink?(entry)

            ::File.lstat(entry) if strict
            if ::File.directory?(entry)
              ::Dir.children(entry).each { |c| walk(::File.join(entry, c), extensions, results, strict: strict, &) }
            elsif ::File.file?(entry) && extensions.include?(::File.extname(entry).downcase)
              return unless ::File.lstat(entry).nlink == 1

              # Word writes a non-document owner file beside an open document.
              return if basename.start_with?('~$') && ::File.extname(basename).casecmp?('.docx')

              yield :hash if block_given?
              results << build_entry(entry)
            end
          rescue Errno::EPERM, Errno::EACCES, Errno::ELOOP, Errno::ENOENT => e
            raise if strict

            handle_exception(e, level: :warn, operation: 'knowledge.manifest.walk', entry: entry)
          end
          private_class_method :walk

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
