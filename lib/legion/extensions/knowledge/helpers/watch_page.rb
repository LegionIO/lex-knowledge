# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'tempfile'
require 'legion/extensions/knowledge/helpers/manifest_store'
require 'legion/json/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # A position is only an ordering hint. Open paths returned by the
        # current directory listing, never a path obtained from the cursor.
        class WatchPage
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          def self.remote_invocable?(**)
            false
          end

          def self.for_scan(watch:, dry_run:, force:, **)
            return unless watch && watch[:files].positive? && !dry_run && !force

            new(**, **watch.slice(:files, :entries))
          end

          def initialize(manifest:, root_key:, filters:, files:, entries:, **)
            @files = files
            @entries = entries
            @prefix = ::File.join(manifest.fetch(:corpus_path), '')
            @scope = ::Digest::SHA256.hexdigest(json_dump([manifest, root_key, filters]))
            receipt = Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(**manifest)
            @path = "#{receipt.delete_suffix('.manifest.json')}.watch.json"
            @previous = position
            @after = @previous[:after]
            @review = @previous[:review] == true
            @incomplete = @previous[:incomplete] == true
          end

          def reviewing?(**)
            @review
          end

          def hashed!(**)
            @files -= 1
          end

          def unavailable!(**)
            @unavailable = true
            @incomplete = true
          end

          # Resume only the open branch. Within each directory, visit names
          # with a requested suffix before walking down into subdirectories.
          def each_child(directory:, extensions:, **)
            prefix = ::File.join(directory, '').delete_prefix(@prefix)
            if full?
              @last = prefix
              @paused = true
              return
            end

            marker, nested = @after.delete_prefix(prefix).split('/', 2) if @after&.start_with?(prefix)
            order = ->(name) { [extensions.include?(::File.extname(name).downcase) ? 0 : 1, name] }
            names = ::Dir.children(directory).map(&order).sort!
            start = marker && order.call(marker)
            names.each do |key|
              next if start && (key <=> start).negative?
              next if key == start && !nested

              if full?
                @paused = true
                break
              end

              name = key.last
              @entries -= 1 unless key == start
              @last = prefix + name
              yield ::File.join(directory, name)
            end
          end

          # A partial listing proves no deletion. Once traversal completes,
          # check prior receipts in bounded groups with the normal live test.
          def removals(files:, **)
            return [] if @paused || @incomplete

            @last = @review ? @after : nil
            @review = true
            deleted = []
            files.sort.each do |file|
              relative = file.delete_prefix(@prefix)
              next if @last && relative <= @last

              if full?
                @paused = true
                break
              end

              @entries -= 1
              @last = relative
              next unless yield file

              deleted << file
              @files -= 1
            end
            deleted
          end

          # The owning runner advances this only after saving its receipts.
          # Repeating a page after interruption is safe.
          def commit(outcome:, **)
            return if %i[manifest_write_failed stopping storage_unavailable root_changed].include?(outcome[:error])

            if @unavailable && outcome[:success]
              outcome[:success] = false
              outcome[:error] = :incomplete_walk
            end
            @incomplete = true unless outcome[:success]
            value = @paused ? { scope: @scope, review: @review, after: @last, incomplete: @incomplete } : {}
            log.debug { "action=watch_page files=#{outcome[:files_scanned]} pending=#{!value.empty?} incomplete=#{@incomplete}" }
            return if value == @previous

            directory = ::File.dirname(@path)
            ::FileUtils.mkdir_p(directory, mode: 0o700)
            ::Tempfile.create('.watch-', directory, mode: ::File::NOFOLLOW) do |temporary|
              temporary.write(json_dump(value))
              temporary.fsync
              ::File.rename(temporary.path, @path)
            end
          end

          private

          def full?(**)
            @entries.zero? || @files.zero?
          end

          def position(**)
            return {} unless ::File.exist?(@path) || ::File.symlink?(@path)

            stat = ::File.lstat(@path)
            raise IOError, 'invalid watcher position' unless stat.file? && stat.nlink == 1 && stat.owned?

            raw = ::File.open(@path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK, encoding: 'utf-8', &:read)
            state = json_load(raw)
            return {} unless state.is_a?(Hash) && state[:scope] == @scope && (state[:after].nil? || state[:after].is_a?(String))

            state
          end
        end
      end
    end
  end
end
