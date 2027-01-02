# Changelog

## [0.6.40] - 2027-01-02

### Fixed
- Preserve native UUID source-entry ancestry from PostgreSQL-backed Apollo alongside existing integer IDs. Keep original ID values and order, while omitting unsupported ancestry arrays without converting strings into IDs.

## [0.6.39] - 2027-01-02

### Fixed
- Preserve native source identity, content hash and representable issuer lineage in scoped query and retrieval citations, including neighboring passages. Omit absent or unsupported provenance without exposing arbitrary source context or changing retrieval, synthesis or access controls.

## [0.6.38] - 2026-12-31

### Fixed
- Compile the development SQLite and DOCX native dependencies for Ruby 4.1 previews while preserving the native package selection on stable Rubies.
- Stop scheduled ingestion at its next operation boundary during host shutdown and apply lifecycle admission to maintenance timers. Propagate unexpected actor programming errors.

### Changed
- Attribute model-call diagnostics to Knowledge at native debug/info levels.
- Return scoped local reference passages without adding a GAIA-specific privacy marker. Preserve typed reference scope, source revision, passage identity and coordinates.

## [0.6.37] - 2026-12-27

### Fixed
- Resolve renamed source-revision validation helpers and owner-filtered receipt lookups through their defining modules so approved source checks and query source labels work after the helper cleanup.
- Exercise scheduled watcher dispatch through the host Runner boundary in the standalone suite.

## [0.6.36] - 2026-12-26

### Fixed
- Forward scheduled actor arguments through the runner boundary so watcher paging, pacing, resume checkpoints and monitor-scoped maintenance health checks apply on timer ticks.
- Require revocation `scope:` and `revision:` keywords, qualify the process-call sentinel across runners, require the Apollo local reference client, and use prescribed identity lookup forms.
- Remove redundant delegation wrappers and prefix shared source-revision helpers to avoid mixin collisions.

### Changed
- Document the host `request_identity:` injection required for remote identity gating.

## [0.6.35] - 2026-12-26

### Fixed
- Checkpoint privacy-refused revisions as skipped so the scheduled watcher stops re-parsing and re-warning unchanged private content. Corrected or replaced revisions are still re-evaluated, while other ingest behavior is unchanged.

## [0.6.34] - 2026-12-24

### Fixed
- Count current eligible files for monitor status from filesystem metadata. Avoid reading and hashing every document during a status request. Ingestion keeps the same filters, progress checks and checksums.

## [0.6.33] - 2026-12-24

### Fixed
- Report failed retrievals and the reason for ambiguous filenames in both query logs. Distinguish unavailable retrieval from a completed search with zero hits. The response contract and source checks are unchanged.

## [0.6.32] - 2026-12-24

### Fixed
- Leave scheduled corpus watcher callbacks idle during host shutdown or when the host disallows extension dispatch, before resolving monitors or entering the task runner.

## [0.6.31] - 2026-12-24

### Fixed
- Check every passage against the public Apollo client policy before deduplication, filtering or embedding. A denied revision reports `private_gaia_state` and keeps the previous receipt. The watcher can continue to later files without sending the rejected revision to a model on each pass.
- Report invalid UTF-8 in Markdown or plain text as a per-file extraction failure. Keep the previous revision until the source is corrected.

### Changed
- Require `legion-apollo` 0.5.15 or later for the policy check. The `lex-apollo` service remains optional for scans.

## [0.6.30] - 2026-12-24

### Fixed
- Preserve case and whitespace in indexed passage keys. Verify the stored bytes before returning passages, adjacent chunks or excerpts. Older shared entries can cite only their original recorded occurrence until the affected file is imported again.
- Reject ambiguous filenames before ranking, after a concurrent publication and when rechecking a saved citation. A scoped lookup returns no passages, skips synthesis and reports `metadata.retrieval_error` as `ambiguous_source_label`.
- Keep unmonitored roots discoverable when separately imported files contain identical text. Monitored documents can still share identical passages.

## [0.6.29] - 2026-12-24

### Fixed
- Checkpoint explicit file imports without scanning siblings. A later corpus scan reuses the file's receipt.
- Publish completed revisions through Apollo's `is_latest` flag. Preserve the original evidence and shared chunks, retry interrupted publications and restore the last confirmed checkpoint on a failed visibility update.
- Keep historical results from consuming the requested passage count. Apollo 0.4.57 filters before ranking. Older installations receive one bounded lookup and Knowledge verifies the returned receipts before applying `top_k`.

### Added
- Narrow retrieval and synthesis to exact file basenames with `source_labels`. File results include the current `source_label`.
- Allow an authenticated host to check stored citations with `CorpusReceipts.current_sources?`. An optional private verification block can receive exact, digest-checked excerpts. Set `query.source_label_limit` to lower the default eight-item budget.

## [0.6.28] - 2026-12-24

### Added
- Process a bounded page per monitor; the first timer tick occurs at startup. A separate `watcher_entry_limit` bounds traversal through folders with few matching files.
- Resume from a private position scoped to the owner, directory and filters. Save each page’s confirmed receipts before advancing. Verify removals in bounded groups only after a completed walk.

## [0.6.27] - 2026-12-24

### Added
- Give each monitor an optional `exclude` list for file names and relative paths. Skip matching directories before opening them and files before hashing, parsing or embedding.

### Fixed
- Apply the monitor’s extension and exclusion rules to watcher runs, status and health checks. Keep previous checkpoints when a narrower filter omits a file.

## [0.6.26] - 2026-12-23

### Fixed
- Declare the Knowledge retrieval and query tools with a required question, integer limits and Boolean options. The host supplies identity independently of tool inputs.
- Report the retrieval outcome in `metadata.retrieval_status`. Keep empty results distinct from an unavailable plugin or failed lookup. Skip answer generation when retrieval fails.

## [0.6.25] - 2026-12-22

### Added
- Emit a native `gaia_llm_call` log immediately before filtering, embedding and answer synthesis. A batch produces one event. Skipped work produces none.
- Trace Knowledge runs and direct GAIA reference checks through Legion's native logger. Separate previews, processed files, confirmed Apollo writes and saved checkpoints. Report skipped work, unavailable services and partial failures with operation names and counts.

## [0.6.24] - 2026-12-22

### Fixed
- Store inline HTTP text and resolve duplicate chunks under the signed-in person's private principal. Use that principal for quality reports.
- Require the process owner for HTTP file ingestion, scans, monitor changes and maintenance, including previews. Reject missing or unmapped identities before reading the source. Keep scheduled jobs and trusted in-process calls on their existing owner.

## [0.6.23] - 2026-12-22

### Added
- Record confirmed Apollo IDs and occurrence coordinates in the private corpus manifest. Return current source IDs and revision citations, including shared chunks.
- Resolve current, explicitly approved local document revisions for one GAIA agent, relationship, project and purpose. Keep JSON release checks separate from text references.
- Persist owner-managed approval metadata with restrictive permissions and atomic updates. Recheck expiry, identity, file revisions and revocation at use. Forget only the requested agent and relationship, including interrupted updates.

### Fixed
- Leave signed corpus requests unmapped while Data is offline or its identity models are missing or bound to a previous connection. Use the Knowledge monitor registry directly for citation and cleanup checks.
- Keep prior complete revisions visible when a replacement is interrupted. Reject unconfirmed publication, incomplete walks and changed mounts. Recheck ownership and protect shared chunks during cleanup.
- Search Apollo's normalized and legacy document tags, restore scoped source metadata, and keep neighboring chunks within their own section and revision.
- Honor disabled Knowledge settings on manual work. Resolve authenticated callers through their actual identity instead of inheriting the daemon's private access.
- Mark filtering and synthesis as system work. Keep retrieval metrics separate from explicitly rated feedback and use the host's keyword event contract.
- Limit withdrawals to the exact selected project and approval revision. A delayed command cannot withdraw a newer approval for the same path.
- Honor disabled Knowledge settings before reading any local reference. Reject linked aliases that could expose private approval metadata through corpus ingestion.

## [0.6.22] - 2026-12-21

### Added
- `LocalReference.goal_support` lets a planner check an approved revision in the current relationship and project. It returns only the opaque revision ID and the number of distinct matching cues.

### Fixed
- Read synthesized answers from the native one-shot LLM response's `message[:content]`. A missing content field raises a contract error.
- Use `extensions.knowledge.chunker.chars_per_token` for split boundaries, paragraph overlap and token counts. The default remains four characters per token.
- Use the namespaced Apollo entry and access log models for duplicate checks, neighboring chunks and maintenance. Include document chunks that Apollo stores as observations, while excluding archived chunks and retirement notices.
- Keep cleanup within the selected directory and principal. Refuse to archive from an absent or unreadable manifest, and retain checkpoints for completed files during reindexing.
- Load Knowledge defaults before standalone reference lookups and preserve configured values across reloads. Honor disabled timers, custom scan extensions, the manifest directory and paragraph overlap.
- Load the installed Word and PDF extraction handlers on first use. Use the host LLM helper for synthesis and propagate programming errors.

### Changed
- Require Data 1.11.8 or later for SQLite embedding storage and Settings 1.4.5 or later for explicit arrays and reloads.

## [0.6.21] - 2026-12-20

### Fixed
- Let scheduled scans stop between operations when a monitor is removed. Add optional pacing across directories for file reads, embedding requests, duplicate checks and writes.

## [0.6.20] - 2026-12-19

### Fixed
- Skip temporary Word owner files (`~$*.docx`) during corpus scans so opening a document no longer causes a ZIP extraction failure.

## [0.6.19] - 2026-12-19

### Fixed
- Install the `docx` reader with Knowledge so the default corpus scan can extract Word documents through `Legion::Data::Extract`.

## [0.6.18] - 2026-12-19

### Fixed
- Check distinct chunk hashes in bounded batches for the current owner. Request the configured embedding width and send Apollo each vector with its matching provenance.
- Recognize shorter hashes padded by PostgreSQL so retries only embed missing chunks.
- Stop scans between operations on shutdown. Keep failed and interrupted files eligible for retry, preserve completed files, and report extraction, embedding and write failures.

## [0.6.17] - 2026-12-18

### Fixed
- Bind corpus chunks, retirement notices, duplicate checks and scan manifests to the host principal. Refuse unowned writes before reading or embedding files. Scope local lookups and maintenance to the same owner.
- Call Apollo’s content hash with its required keyword. Return failed monitor counts and preserve totals from successful directories if a scan fails.
- Split long paragraphs one chunk at a time without allocating a character array for the entire paragraph.
- Leave the watcher and maintenance timers idle with no configured corpus. A pathless ingestion uses the configured monitors and reports zero work for an empty list.
- Expand home-relative monitor paths and honor each directory's file types during ingestion. Skip symbolic links and preserve the manifest when a directory is offline.

### Added
- Retrieve bounded verbatim excerpts from an explicitly approved, scope-matched local reference. Preserve section, paragraph and line locations across multilingual searches without file access, model calls or ingestion.

### Changed
- Keep all extension defaults in the Knowledge entry point. The watcher, maintenance runner and local reference matcher read the settings supplied by the host.
- Make `Legion::Extensions::Knowledge::Helpers::LocalReference.matches` stateless and read validated cue, passage and window limits from `extensions.knowledge.local_reference` on each lookup. Existing defaults and scope checks remain in effect.

## [0.6.15] - 2026-05-07

### Fixed
- Knowledge ingest now sends Apollo chunk provenance through `context:` while retaining metadata compatibility, so source file, heading, section path, chunk index, and token count persist with document chunks.
- Batch embedding now falls back to per-chunk `Legion::LLM.embed` when `embed_batch` is unavailable.
- Retired corpus files now emit explicit observation entries tagged `retired` instead of using an Apollo-unknown `document_retired` content type.
- Retrieval and synthesis failures are logged through helper-based exception handling, and synthesis returns `nil` instead of presenting error strings as answers.
- Monitor-only installs now enable the maintenance actor without requiring `corpus_path`.
- Quality reports count Apollo query access logs with the `query` action recorded by lex-apollo.

## [0.6.14] - 2026-05-06

### Changed
- Knowledge defaults are now declared directly in `Knowledge.default_settings`, and helpers, runners, actors, and JSON sidecar persistence use Legion logging, settings, and JSON helpers end to end.

## [0.6.13] - 2026-05-06

### Added
- Knowledge ingest now supports optional LLM-based chunk filtering through `knowledge.ingest.filter_prompt`, with confidence thresholding, content-hash caching, and a runner-level `filter: false` bypass for no-filter ingest flows.

## [0.6.12] - 2026-05-06

### Added
- Query and retrieve runners now support optional neighbor expansion (`expand_neighbors: true`, `neighbor_radius:`) to include adjacent document chunks around Apollo retrieval hits.

### Fixed
- Knowledge ingest now sends chunk source metadata as Apollo `context` so `source_file` and `chunk_index` are available for neighbor retrieval.

## [0.6.11] - 2026-05-06

### Fixed
- Knowledge ingest and maintenance now resolve Apollo data models through the namespaced `Legion::Data::Model::Apollo::*` classes introduced by the legion-data schema cleanup, with fallback support for legacy Apollo model constants.

## [0.6.10] - 2026-04-28

### Fixed
- Chunker `content_hash` now uses MD5 + whitespace normalization (matching `Legion::Extensions::Apollo::Helpers::Writeback.content_hash`) instead of raw SHA-256. This keeps knowledge chunk deduplication aligned with Apollo writeback and avoids insert truncation on deployments whose `apollo_entries.content_hash` column is still fixed at 32 characters.
- `upsert_chunk_with_embedding` now requires an explicit `{success: true}` from `handle_ingest` before reporting `:created`/`:updated`. Failure hashes, missing success keys, and non-Hash returns are reported as `:skipped` with a warn log instead of false-positive success counts.

## [0.6.9] - 2026-04-27

### Fixed
- `Manifest.scan` no longer crashes on `Errno::EPERM`/`EACCES` encountered during corpus walk (common on macOS for TCC-protected paths like `~/Library/Accounts`). Unreadable subdirs are pruned with a debug log; scan continues. Replaced `Find.find` with a recursive walker that rescues per-dir; also tolerates `Errno::ELOOP` and `Errno::ENOENT` for files that disappear mid-scan.

## [0.6.7] - 2026-04-15

### Fixed
- `Runners::Query.retrieve_chunks` now extracts the `entries` array from `retrieve_relevant`'s Hash response instead of returning the Hash directly, preventing `TypeError: no implicit conversion of Symbol into Integer` on `knowledge query`
- `Runners::Maintenance.health` now returns `{ success: false, error: 'corpus_path is required' }` when called with `path: nil` and no settings fallback, instead of raising `TypeError: no implicit conversion of nil into String`; falls back to `Legion::Settings.dig(:knowledge, :corpus_path)` when available

## [0.6.6] - 2026-03-31

### Fixed
- `chunk_exists?` queries by `content_hash` column directly instead of LIKE on `text[]` tags column

## [0.6.5] - 2026-03-31

### Fixed
- `chunk_exists?` uses cross-DB `Sequel.like` instead of PostgreSQL-only `pg_array_op`

## [0.6.4] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.6.3] - 2026-03-28

### Fixed
- `CorpusWatcher` and `MaintenanceRunner` actors now override `time` instead of `every_interval` — the `Every` actor base class uses `time` for `Concurrent::TimerTask` interval, causing both actors to fire every 1 second instead of 300s/21600s

## [Unreleased]

### Added
- `Runners::Ingest#ingest_content` — accepts string content directly for network absorbers, skips file extraction
- `Runners::Monitor` module for multi-directory corpus management
- `add_monitor`, `remove_monitor`, `list_monitors`, `monitor_status`, `resolve_monitors` runner methods
- `MonitorReload` transport message (`knowledge.monitor.reload`) for hot-reload signaling
- `CorpusWatcher` now iterates `monitors[]` array instead of single `corpus_path`

### Changed
- `ingest_corpus` accepts optional `monitors:` kwarg for batch multi-path ingestion
- `CorpusWatcher#enabled?` uses `Runners::Monitor.resolve_monitors` (backwards compat with legacy `corpus_path`)

## [0.6.1] - 2026-03-26

### Changed
- set remote_invocable? false for local dispatch

## [0.5.0] - 2026-03-26

### Added
- `Runners::Maintenance` module: `detect_orphans`, `cleanup_orphans`, `reindex`, `health`, `quality_report`
- `Runners::Query#record_feedback` for explicit quality feedback with SHA256 question hashing
- Enriched response metadata in `query()` and `retrieve()`: confidence_avg, confidence_range, distance_range, source_files, source_file_count, all_embedded, statuses
- Implicit feedback tracking: `query()` auto-records feedback after successful retrieval
- `Actor::MaintenanceRunner`: periodic health check actor (6-hour default interval)
- `quality_report` surfaces hot chunks, cold chunks, low-confidence chunks, and summary stats

### Changed
- `query()` metadata hash now includes 7 additional fields (backwards-compatible addition)
- `retrieve()` metadata hash now matches `query()` structure (minus latency_ms)

## [0.4.0] - 2026-03-26

### Changed
- Batch embedding in ingest pipeline: `process_file` now calls `Legion::LLM.embed_batch` once per file instead of one embed call per chunk, reducing API round-trips significantly
- Added `batch_embed_chunks` and `upsert_chunk_with_embedding` private methods to support batched ingest path
- Graceful fallback: if `embed_batch` fails or LLM is unavailable, chunks ingest without embeddings (closes #2)

## [0.3.0] - 2026-03-26

### Added
- `Helpers::ManifestStore`: JSON sidecar persistence for corpus manifests (`~/.legionio/knowledge/<hash>.manifest.json`). Atomic writes (write `.tmp` then rename), graceful fallback to `[]` on error.
- `Runners::Corpus#manifest_path`: exposes the sidecar file path for CLI introspection
- PDF and DOCX parsing via `Legion::Data::Extract` when available; falls back to `{ error: 'unsupported format' }` when absent
- Markdown heading depth expanded from H1/H2 to full H1–H6 with correct ancestry stack (`section_path` now tracks full parent chain)

### Changed
- `Runners::Ingest#ingest_corpus` is now delta-driven: loads previous manifest, diffs against current scan, and only processes added/changed files. Removed files trigger a soft-delete signal to Apollo. `force: true` bypasses delta and processes all files. `dry_run: true` skips manifest persistence.
- Response hash from `ingest_corpus` now includes `files_added`, `files_changed`, `files_removed` in addition to chunk counts

## [0.2.0] - 2026-03-24

### Added
- Transport layer: knowledge exchange, ingest queue, ingest message
- CorpusWatcher actor: interval-based corpus re-ingestion (configurable via `knowledge.actors.watcher_interval`)
- CorpusIngest subscription actor: AMQP-based file ingestion
- `corpus_stats` implementation: file count, chunk estimate, total bytes
- Integration specs: end-to-end scan->parse->chunk->ingest pipeline

### Fixed
- `chunk_exists?` now queries Apollo data model directly instead of passing unsupported kwargs
- `generate_embedding` uses `Legion::LLM.embed` with correct return value extraction

## [0.1.1] - 2026-03-24

### Added
- GitHub Actions CI workflow (reusable workflows from LegionIO/.github)

## [0.1.0] - 2026-03-24

### Added
- Initial release: corpus scanner, markdown/text parser, token-aware chunker
- Ingest pipeline writes document chunks to Apollo as knowledge entries
- Query runner with optional LLM synthesis over retrieved chunks
