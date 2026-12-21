# frozen_string_literal: true

require 'digest'
require 'legion/data'
require 'legion/extensions/knowledge/helpers/corpus_identity'
require 'sequel/extensions/pg_json_ops'
require 'timeout'

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Query
          include Legion::Extensions::Helpers::Lex
          extend Legion::Extensions::Helpers::LLM
          extend Legion::Logging::Helper
          extend Legion::JSON::Helper
          extend Legion::Settings::Helper

          module_function

          def query(question:, top_k: nil, synthesize: true, expand_neighbors: false, neighbor_radius: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            resolved_k = top_k.nil? ? settings[:query][:top_k] : top_k
            resolved_radius = neighbor_radius.nil? ? settings[:query][:neighbor_radius] : neighbor_radius

            chunks = retrieve_chunks(
              question,
              resolved_k,
              expand_neighbors: expand_neighbors,
              neighbor_radius:  resolved_radius
            )

            # The LLM plugin is optional for retrieval-only installations.
            answer = synthesize_answer(question, chunks) if synthesize && defined?(Legion::LLM)

            latency_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round

            score = average_score(chunks)
            unless chunks.empty?
              record_feedback(
                question:        question,
                chunk_ids:       chunks.filter_map { |c| c[:id] },
                retrieval_score: score.to_f,
                synthesized:     !answer.nil?
              )
            end

            {
              success:  true,
              answer:   answer,
              sources:  chunks.map { |c| format_source(c) },
              metadata: build_metadata(chunks, score, latency_ms)
            }
          rescue IOError, SystemCallError, Timeout::Error, Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.query')
            { success: false, error: e.message }
          end

          def retrieve(question:, top_k: nil, expand_neighbors: false, neighbor_radius: nil, **)
            resolved_k = top_k.nil? ? settings[:query][:top_k] : top_k
            resolved_radius = neighbor_radius.nil? ? settings[:query][:neighbor_radius] : neighbor_radius
            chunks          = retrieve_chunks(
              question,
              resolved_k,
              expand_neighbors: expand_neighbors,
              neighbor_radius:  resolved_radius
            )

            {
              success:  true,
              sources:  chunks.map { |c| format_source(c) },
              metadata: build_metadata(chunks, average_score(chunks))
            }
          rescue IOError, SystemCallError, Timeout::Error, Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.retrieve')
            { success: false, error: e.message }
          end

          def record_feedback(question:, chunk_ids:, retrieval_score:, synthesized: true, rating: nil, **)
            question_hash = ::Digest::SHA256.hexdigest(question.to_s)[0, 16]
            emit_feedback_event(
              question_hash:   question_hash,
              chunk_ids:       chunk_ids,
              retrieval_score: retrieval_score,
              synthesized:     synthesized,
              rating:          rating
            )
            { success: true, question_hash: question_hash, rating: rating }
          rescue IOError, SystemCallError, Timeout::Error, Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.record_feedback')
            { success: false, error: e.message }
          end

          def retrieve_chunks(question, top_k, expand_neighbors:, neighbor_radius:)
            # Corpus inspection does not require the optional Apollo plugin.
            return [] unless defined?(Legion::Extensions::Apollo::Runners::Knowledge)

            owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.current
            return [] if owner.empty?

            result = Legion::Extensions::Apollo::Runners::Knowledge.retrieve_relevant(
              requesting_principal_id: owner[:identity_principal_id],
              query:                   question,
              limit:                   top_k,
              tags:                    ['document_chunk']
            )
            chunks = result.is_a?(Hash) && result[:success] ? Array(result[:entries]) : []
            return chunks unless expand_neighbors && !chunks.empty? && neighbor_radius.to_i.positive? && Legion::Data.connected?

            merge_neighbor_chunks(chunks.flat_map do |chunk|
              neighbor_window_for(chunk: chunk, radius: neighbor_radius.to_i, principal_id: owner[:identity_principal_id])
            end)
          rescue IOError, SystemCallError, Timeout::Error, Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.retrieve_chunks')
            []
          end
          private_class_method :retrieve_chunks

          def neighbor_window_for(chunk:, radius:, principal_id:)
            context = chunk_context(chunk)
            if (context[:source_file].nil? || context[:chunk_index].nil?) && chunk[:id]
              stored = Legion::Data::Model::Apollo::Entry.where(id: chunk[:id], access_scope: 'private', identity_principal_id: principal_id,
                                                                source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                                         .exclude(status: 'archived').get(:source_context)
              context.merge!(normalize_context(stored))
            end
            return [chunk] unless context[:source_file] && !context[:chunk_index].nil?

            # Apollo stores document chunks as observations. Identify them by
            # the writing channel and chunk coordinates, including on SQLite.
            source = Sequel.pg_jsonb_op(:source_context)
            index = Sequel.cast(source.get_text('chunk_index'), Integer)
            center = context[:chunk_index].to_i
            window = { source.get_text('source_file') => context[:source_file], index => (center - radius)..(center + radius) }
            window[source.get_text('heading')] = context[:heading] if context[:heading]
            rows = Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id,
                                                            source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                                     .exclude(status: 'archived').where(window).order(index).map { |entry| chunk_from_entry(entry) }
            hit = chunk.merge(metadata: context)
            rows.reject! { |row| chunk_dedupe_key(row) == chunk_dedupe_key(hit) }
            rows << hit
            rows.sort_by { |row| chunk_context(row)[:chunk_index].to_i }
          rescue Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.neighbor_window')
            [chunk]
          end
          private_class_method :neighbor_window_for

          def chunk_from_entry(values)
            context = normalize_context(values[:source_context] || values[:metadata] || values[:context])

            {
              id:               values[:id],
              content:          values[:content],
              content_type:     values[:content_type],
              confidence:       values[:confidence],
              tags:             values[:tags],
              source_agent:     values[:source_agent],
              knowledge_domain: values[:knowledge_domain],
              status:           values[:status],
              content_hash:     values[:content_hash],
              metadata:         context
            }.compact
          end
          private_class_method :chunk_from_entry

          def merge_neighbor_chunks(chunks)
            chunks.each_with_object({}) do |chunk, merged|
              key = chunk_dedupe_key(chunk)
              merged[key] ||= chunk
            end.values
          end
          private_class_method :merge_neighbor_chunks

          def synthesize_answer(question, chunks)
            context_text = chunks.map { |c| c[:content] }.join("\n\n---\n\n")
            prompt = if context_text.empty?
                       question
                     else
                       "You are a helpful assistant. Use the context below to answer the question.\n\n" \
                         "Context:\n#{context_text}\n\nQuestion: #{question}\n\nAnswer:"
                     end

            result = llm_chat(prompt, caller: { extension: 'lex-knowledge' })
            result.is_a?(Hash) ? result[:content] : result.content
          rescue IOError, SystemCallError, Timeout::Error, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.synthesize_answer')
            nil
          end
          private_class_method :synthesize_answer

          def format_source(chunk)
            {
              content:     chunk[:content],
              source_file: chunk.dig(:metadata, :source_file) || chunk[:source_file],
              heading:     chunk.dig(:metadata, :heading)     || chunk[:heading],
              chunk_index: chunk.dig(:metadata, :chunk_index) || chunk[:chunk_index],
              distance:    chunk[:distance] || chunk[:score]
            }
          end
          private_class_method :format_source

          def chunk_context(chunk)
            context = normalize_context(chunk[:metadata] || chunk[:source_context] || chunk[:context])
            context[:source_file] ||= chunk[:source_file]
            context[:chunk_index] ||= chunk[:chunk_index]
            context[:heading] ||= chunk[:heading]
            context
          end
          private_class_method :chunk_context

          def normalize_context(context)
            context = json_load(context) if context.is_a?(String) && !context.strip.empty?
            (Hash.try_convert(context) || {}).transform_keys(&:to_sym)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.normalize_context')
            {}
          end
          private_class_method :normalize_context

          def chunk_dedupe_key(chunk)
            chunk[:id] || chunk[:content_hash] || [
              chunk_context(chunk)[:source_file],
              chunk_context(chunk)[:chunk_index],
              chunk[:content]
            ]
          end
          private_class_method :chunk_dedupe_key

          def average_score(chunks)
            return nil if chunks.empty?

            scores = chunks.filter_map { |c| c[:distance] || c[:score] }
            return nil if scores.empty?

            (scores.sum.to_f / scores.size).round(4)
          end
          private_class_method :average_score

          def build_metadata(chunks, score, latency_ms = nil)
            confidences = chunks.filter_map { |c| c[:confidence] }
            distances   = chunks.filter_map { |c| c[:distance] }
            source_names = chunks.filter_map do |c|
              c.dig(:metadata, :source_file) || c[:source_file]
            end.uniq
            statuses = chunks.group_by { |c| c[:status] }.transform_values(&:size)

            meta = {
              retrieval_score:   score,
              chunk_count:       chunks.size,
              confidence_avg:    confidences.empty? ? nil : (confidences.sum.to_f / confidences.size).round(4),
              confidence_range:  confidences.empty? ? nil : confidences.minmax,
              distance_range:    distances.empty?   ? nil : distances.minmax,
              source_files:      source_names,
              source_file_count: source_names.size,
              all_embedded:      chunks.none? { |c| zero_embedding?(c) },
              statuses:          statuses
            }
            meta[:latency_ms] = latency_ms unless latency_ms.nil?
            meta
          end
          private_class_method :build_metadata

          def zero_embedding?(chunk)
            emb = chunk[:embedding]
            return true if emb.nil?

            emb.is_a?(Array) && (emb.empty? || emb.all?(&:zero?))
          end
          private_class_method :zero_embedding?

          def emit_feedback_event(question_hash:, chunk_ids:, retrieval_score:, synthesized:, rating:)
            return unless defined?(Legion::Events)

            Legion::Events.emit('knowledge.query_feedback', {
                                  question_hash:   question_hash,
                                  chunk_ids:       chunk_ids,
                                  retrieval_score: retrieval_score,
                                  synthesized:     synthesized,
                                  rating:          rating
                                })
          rescue IOError, SystemCallError, Timeout::Error, Sequel::Error => e
            handle_exception(e, level: :warn, operation: 'knowledge.query.emit_feedback_event')
            nil
          end
          private_class_method :emit_feedback_event
        end
      end
    end
  end
end
