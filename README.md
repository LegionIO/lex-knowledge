# lex-knowledge

Document corpus ingestion and knowledge query pipeline for LegionIO.

`lex-knowledge` walks a directory of documents, parses them into sections, splits sections into token-aware chunks, and writes each chunk to Apollo as a searchable knowledge entry. A query runner retrieves relevant chunks via semantic search and optionally synthesizes an answer through the LLM pipeline.

## Phase A: Corpus Ingestion

This gem implements Phase A of the knowledge pipeline:

- **Manifest**: file walker with SHA256 fingerprinting and incremental diff support
- **Parser**: section-aware extraction for Markdown and plain text
- **Chunker**: paragraph-respecting splits with configurable token budget and overlap
- **Ingest runners**: full corpus or single-file ingestion, writing chunks to Apollo
- **Query runners**: retrieval-only or retrieval + LLM synthesis

Knowledge uses `Legion::Data::Extract` for Word and PDF files. It installs the `docx` reader for Word files. PDF extraction requires the optional `pdf-reader` gem.

## Reading Knowledge logs

Knowledge uses the host's tagged logger and preserves the caller's log context.
At the info level, a corpus run reports the file and chunk totals for each root.
A successful preview reports planned chunks. A saved checkpoint means the
manifest replacement and directory sync finished. A run can save completed
files and still report an incomplete scan when another file failed.

Enable debug logging to follow extraction, filtering, deduplication, embedding,
Apollo acknowledgments and receipt checks. Direct GAIA lookups report how many
approved revisions and passages remained available. The progress messages use
operation names, decisions and counts without printing the source text, paths,
queries or identities. Existing exception reports use the framework's
`handle_exception` mechanism.

Look for `action=llm_call source=lex-knowledge` immediately before a model
call: embedding events use debug, filtering and synthesis use info. Filtering
and synthesis report the user message size in bytes. A batch reports its item
count and dimensions once. A single-item provider reports each submitted text's byte count and
position. These events count attempts, including calls that fail. Retrieval
and storage delegated to Apollo do not create additional Knowledge events.

## Usage

Run these examples after the LegionIO host has loaded its extension helpers
and established a process identity. The local reference matcher below can
also run independently.

```ruby
require 'legion/extensions/knowledge'

# Ingest an entire directory
Legion::Extensions::Knowledge::Runners::Ingest.ingest_corpus(
  path:    '/path/to/docs',
  dry_run: false,
  force:   false
)
# => { success: true, files_scanned: 12, chunks_created: 84, chunks_skipped: 0, chunks_updated: 0 }

# Ingest a single file
Legion::Extensions::Knowledge::Runners::Ingest.ingest_file(
  file_path: '/path/to/docs/guide.md'
)
# => { success: true, file: '...', chunks_created: 7, chunks_skipped: 0, chunks_updated: 0 }

# Query with LLM synthesis
Legion::Extensions::Knowledge::Runners::Query.query(
  question:   'How does Legion route tasks?',
  top_k:      5,
  synthesize: true
)
# => { success: true, answer: '...', sources: [...], metadata: { retrieval_score: 0.87, chunk_count: 5, latency_ms: 312 } }

# Retrieval only (no LLM)
Legion::Extensions::Knowledge::Runners::Query.retrieve(
  question: 'What is a LEX extension?',
  top_k:    3
)
# => { success: true, sources: [...], metadata: { chunk_count: 3 } }
```

### Search from a LegionIO tool client

Call `legion-knowledge-query-retrieve` to get sources without generating
an answer. Call `legion-knowledge-query-query` for synthesis, or set
`synthesize` to `false` on that tool for retrieval alone. Both tools require
`question`. The host supplies the identity. For example, send this input
to the retrieval tool to include one adjacent chunk on each side.

```json
{ "question": "How does task routing work?", "top_k": 3, "expand_neighbors": true, "neighbor_radius": 1 }
```

Use a positive integer for `top_k` and a nonnegative integer for `neighbor_radius`.
Omit either control to use the deployment settings. Inspect
`metadata.retrieval_status` together with `sources`. A `completed` search
can have zero hits. A `failed` search produced no usable result and skips
synthesis. An `unavailable` search means the optional Apollo plugin was
absent. The outer `success` field retains its existing meaning for callers
that handle an empty result. Only matching passages count as evidence.

To search specific documents, pass `source_labels` to either tool. The
example below selects the current indexed copy of a garden guide.

```json
{ "question": "Which nozzle waters the west bed?", "top_k": 1, "source_labels": ["garden.md"] }
```

Use one to eight exact, case-sensitive basenames of up to 255 UTF-8 bytes
each. The schema advertises the eight-item ceiling. Lower
`query.source_label_limit` to enforce a smaller batch at runtime. Paths
and control characters are invalid. The lookup checks the
authenticated owner's completed receipts and never opens source files.
A scoped query skips synthesis when no matching passage survives.

In 0.6.30 and later, each requested name must identify at most one indexed
document. If two documents share a requested name, the entire lookup returns
no passages with `metadata.retrieval_status` set to `failed` and
`metadata.retrieval_error` set to `ambiguous_source_label`. This check runs
before ranking, even with `top_k: 1` or identical document text. Choose a
unique filename for the intended document. An unfiltered search can still
show multiple documents with their `document_id` and `revision`.

Query and retrieval citations also preserve an available source's `source_agent`,
`source_provider`, `source_channel`, `knowledge_domain` and native `content_hash`.
That hash retains the source store's meaning; it is not an exact-content SHA-256
guarantee. Existing revision and document coordinates remain unchanged. When issued,
safe scalar `kind`, `source_kind`, `family`, `derivation` and `membership_revision`
values of at most 320 UTF-8 bytes and positive-integer or UUID `source_entry_ids` remain
available as provenance. Missing or unsupported metadata is omitted. Citations do
not return arbitrary source context or infer publication identity or independent
evidence from a retrieval.

## Local reference evidence

Use the stateless matcher with one frozen revision approved through
`Legion::Apollo::Local` for the authenticated owner and project. It can run
without loading the LegionIO host.

```ruby
require 'legion/extensions/knowledge/helpers/local_reference'

passages = Legion::Extensions::Knowledge::Helpers::LocalReference.matches(
  scope: scope, reference: approved_revision, cues: ['solar', 'temperature']
)
```

Each lookup keeps its cues and results local to that call. Missing approval,
a mismatched scope or an absent Apollo provider returns an empty array. The
matcher reads only the approved text in memory. It accepts no paths and
performs no indexing, embedding, synthesis or publication.

Each candidate preserves the document and passage IDs, one-based section,
paragraph and line, zero-based byte offset within the paragraph, and a
verbatim UTF-8 excerpt. Matching uses normalized literal Unicode cues.
The caller decides how to use the scoped excerpts. The matcher adds no
workload-specific privacy marker; the typed reference retains its source scope.

For goal selection, use `LocalReference.goal_support` with the same
`scope:`, `reference:` and `cues:` keywords. Its only fields are
`document_id` and `matched_count`, the number of distinct cues matched
in the strongest passage. A disabled extension, wrong scope, absent grant
or missing match returns `nil`. Each decision needs a current grant. A match
can help prioritize an existing need and never counts as human feedback.

## Approving one revision for GAIA

On a host with the Coldstart owner command, sign in as the person who
will use the reference. Run the command on the same machine and under the
same operating-system account as the local daemon.

```sh
legionio coldstart ingest ./guide.md --approve
legionio coldstart ingest ./guide.md --revoke
```

The daemon authenticates the person and supplies the relationship and
project scope. Only the local command handles the file path. Add
`--expires-at 2027-06-01T00:00:00Z` for an explicit deadline. For a
data-only JSON release fixture, use `--purpose release_check` on both
commands. The default `reference` purpose accepts only Markdown and text.
Use one regular file you own. Links, directories, ambiguous paths and
group- or world-writable sources are rejected.

The private `.knowledge-sources/approvals` file under the first native
settings directory holds metadata, including absolute paths, and never
stores source contents. It is separate from the JSON settings loader.
Each decision checks the current grant, scope, expiry, file identity and
content digest. Withdrawal targets the same project, purpose and exact
approval revision, then takes effect without a restart. A
changed or replaced file needs new approval even if its text is restored.
Forgetting a relationship clears its managed approvals and leaves the
original files untouched.

Trusted host integrations can instead configure `approved_sources` with
the metadata returned by `Legion::Gaia.source_approval` for a specific
identity and project. Treat those records as private settings and remove
them through normal configuration reload. Keep configured and CLI-managed
paths separate. Plain paths, past corpus scans and model messages cannot
authorize a source.

`ApprovedSources.current(agent_id:, scope:)` returns frozen Apollo
references for the selected scope. Use `current_revisions` at commit to
check the active document IDs and approval revisions without reading the
source bodies. Each explicit reapproval gets a fresh revision. These
lookups perform no directory scan, embedding, broker send or corpus write.
An absent Apollo reference provider leaves this feature inactive.

## Configuration

The extension reads `extensions.knowledge` through the native settings helper.
`Legion::Extensions::Knowledge.default_settings` supplies defaults both in the
host and when GAIA loads the local reference matcher on its own. Existing
configuration wins, including explicit empty lists, zero rates and disabled timers.

```yaml
extensions:
  knowledge:
    enabled: true
    monitors: []
    approved_sources: []
    approved_source_limit: 4
    approved_source_bytes: 262144
    corpus_path: null
    manifest_directory: ~/.legionio/knowledge
    scan_extensions: [".md", ".txt", ".docx", ".pdf"]
    monitor_extensions: [".md", ".txt"]
    actors:
      watcher_interval: 300
      watcher_operations_per_second: 0
      watcher_page_size: 0
      watcher_entry_limit: 256
      maintenance_interval: 21600
    ingest:
      batch_size: 32
      embedding_dimensions: 1024
      filter_prompt: null
      filter_threshold: 0.5
    maintenance:
      stale_threshold: 0.3
      cold_chunk_days: 7
      quality_report_limit: 10
    local_reference:
      max_cues: 8
      max_cue_bytes: 120
      max_passages: 24
      excerpt_bytes: 480
      overlap_bytes: 128
    chunker:
      max_tokens: 512
      overlap_tokens: 128
      chars_per_token: 4
    query:
      top_k: 5
      neighbor_radius: 1
      manifest_limit: 16
      source_label_limit: 8
      source_entry_limit: 2048
```

### Watching directories

Knowledge writes document chunks and retirement notices to Apollo with
`access_scope: private` and the host process’s database principal ID.
A monitor path, request field or display name cannot choose the owner.
If there is no positive principal ID, ingestion returns `identity_required`
before reading files or requesting embeddings. An empty monitor list still
does no work.

Manifests and duplicate checks are per principal. Each person’s first scan
rechecks files previously tracked by a path-only manifest. Existing global
rows remain unchanged. Private Apollo access controls who can retrieve the
stored entry. The configured embedding provider still receives the chunk.

Set `extensions.knowledge.monitors` in a JSON file under `~/.legionio/settings/`.
The list defaults to `[]`. When the list is empty and the legacy `corpus_path`
is unset, the watcher and maintenance timers dispatch no work.

```json
{
  "extensions": {
    "knowledge": {
      "monitors": [
        "~/reference",
        { "path": "~/notes", "extensions": [".md"], "exclude": ["drafts", "archive/private", "*.local.md"], "label": "notes" }
      ]
    }
  }
}
```

The watcher expands `~` for the daemon user and scans subdirectories every
300 seconds by default. A path without a filter includes Markdown, text,
PDF and DOCX files. PDF and DOCX extraction requires the corresponding
Legion Data extractors. Scans skip hidden entries, symbolic links, hard links and
temporary Word owner files (`~$*.docx`).
Use `scan_extensions` for unfiltered scans and `monitor_extensions` for
directories registered through `add_monitor` without an explicit file list.
A monitor’s own `extensions` list also applies to status, health and
path-based scans of that root. Additional file filters can narrow the list.
Monitor status counts readable files from their current metadata, including
changes since the last scan. It does not hash file contents or advance the
watcher. A file count alone does not establish successful indexing.
Each directory and principal has a separate checkpoint under
`manifest_directory`. Scans leave
offline directories alone.

Starting with 0.6.29, an explicit `ingest_file` updates one receipt in the
nearest configured monitor's checkpoint, or in its parent directory's
checkpoint when no monitor covers it. It inspects only the requested file.
The next directory scan can reuse its digest and confirmed chunk IDs.

In 0.6.27 and later, `exclude` defaults to `[]`. Patterns match without
regard to case. A name such as `drafts` or `*.local.md` matches anywhere in
this monitor. A pattern with a slash, such as `archive/private`, matches
relative to its root. A matching directory and its contents are skipped
before the watcher lists the directory. Matching files are skipped before
hashing or processing. This leaves earlier checkpoints and indexed content
intact. Exclusions apply to corpus scans. They do not revoke existing
approvals or block an explicit single-file import.

Older watchers ignore `exclude`. Set `extensions.knowledge.min_version` to
`"0.6.27"` and verify that version is loaded before enabling a monitor that
depends on exclusions.

Only a complete walk can establish that a source disappeared. A denied
subtree, replaced mount point or corrupt checkpoint leaves the previous
revision intact. Each completed file records the accepted Apollo entry IDs,
section and chunk coordinates, and counts for expected and deliberately
filtered chunks. A queued publication or a similar entry that received a
confidence adjustment cannot confirm storage of the new text.

Set `extensions.knowledge.actors.watcher_operations_per_second` to a positive
integer to space out file hashes, parsing, filter calls, duplicate checks,
embedding requests and Apollo writes across the scheduled scan. For example,
`1` starts at most one of these operations per second. This controls the
start rate, not the size of a single file or batch. The default `0` leaves
pacing off. Manually submitted jobs keep their normal speed.

For a large corpus, version 0.6.28 adds scheduled pages. For example, set
`watcher_page_size` to `1`, `watcher_entry_limit` to `256`,
`watcher_interval` to `1` and `watcher_operations_per_second` to `1` under
`extensions.knowledge.actors`. The timer starts immediately. Each callback
gives every active directory up to one file, with the same pacing across
directories. A file may still contain multiple chunks or batches. The
interval is the delay between callbacks. The default page size of `0` keeps
full scans on the existing schedule. Manual scans and previews still run in
full.

Each page sorts the names in the directories it reaches, visiting matching
file names first. It inspects at most `watcher_entry_limit` new entries per
monitor. Resuming a nested directory also revisits its ancestors. A private
`.watch.json` file next to the manifest records position, separate from the
confirmed file receipts. After a complete walk, the watcher checks possible
removals in bounded groups. An interrupted page, an unreadable subtree or a
changed root cannot retire unvisited files. Files added before the current
position are picked up on the next pass.

Removing a monitor stops its scheduled scan at the next operation boundary.
Completed files keep their checkpoints. Set `extensions.knowledge.enabled` to
`false` before startup to disable the entire extension.

Set `chunker.chars_per_token` to a positive integer to tune the token estimate
for your corpus. Knowledge counts Unicode characters and uses the same ratio
for chunk size, paragraph overlap and the reported token count. For example,
at two characters per token, a 512-token chunk holds up to 1,024 characters.
Set `chunker.overlap_tokens` to zero to keep paragraphs separate at a split.

For each file, Knowledge checks distinct hashes in batches of up to
`ingest.batch_size`. Each lookup selects only live hashes for this principal.
The embedding request uses `ingest.embedding_dimensions`, which must match
the Apollo column width. Both settings take positive integers. Each vector
travels with its model and embedding space. Invalid results fail the chunk.

Check `success`, `files_failed` and `chunks_failed` on a scan. Duplicates
and intentionally filtered chunks count as skipped. A failed or interrupted
file stays pending for the next scan, which checks for chunks already stored.
On shutdown, the active operation can finish and Knowledge saves progress
for completed files before returning `error: :stopping`.

Markdown and plain text must be valid UTF-8. Invalid bytes fail that file
with `extraction_failed` and a log detail of `invalid_utf8`. Correct the
source encoding to retry it on a later pass.

Starting with 0.6.31, Knowledge checks each passage against the Apollo
client's private-state policy before deduplication, filtering or embedding.
A heading is also an Apollo tag. If any passage is restricted, the revision
fails with `private_gaia_state` before a model receives it, even when the
same passage appears under an allowed heading. Apollo still applies its own
checks on write. Neither failure replaces the previous receipt. The watcher
continues to later files and checks pending revisions again on the next pass.

Use only folders intended for ingestion. The configured embedding provider
may receive document text, and Apollo may store searchable chunks.
After changing the settings file, reload the daemon settings or restart the
daemon. To stop scanning, clear the list and unset any legacy `corpus_path`.

The job engine reads `actors.watcher_interval` and `actors.maintenance_interval`
when creating each timer. Set either interval independently in seconds. Positive,
finite numbers are valid, including fractional seconds. An omitted interval
inherits its extension default. A malformed section or invalid interval raises
`ArgumentError` before the affected timer starts.

Each lookup reads the current `local_reference` settings once. Omitted keys
keep their defaults. Deployments can lower the limits shown above. Request
arguments cannot override them. An excess cue count rejects the lookup and
an oversized individual cue is ignored.

Use positive integers, with zero also allowed for `overlap_bytes`. The largest
cue must fit in one excerpt. Leave at least four bytes between `excerpt_bytes`
and `overlap_bytes` so that every window advances by a complete UTF-8 character.
Invalid limits raise `ArgumentError` before the matcher reads the document.

### Private queries and maintenance

The host passes the authenticated middleware request as `request_identity:`
for queries, ingestion, status, maintenance and monitor operations.
Always pass the middleware result, even when it is `nil`. A local human
must match the bound process identity. A signed human needs one active
identity mapping for that login provider
and issuer-scoped key. Missing, ambiguous and non-human identities return
`identity_required`. Signed requests also return `identity_required` with
no sources when Data is offline, an identity model is unavailable, or a
model still points to a previous database connection. The host owns model
loading and reconnection. Trusted in-process jobs without a request continue
using the process principal. A request body cannot choose a database ID.

Remote identity gating requires the host's `/api/knowledge/*` module, or an
equivalent dispatch layer that injects `request_identity:` from the authenticated
request. Without that host integration, remote runner dispatch uses the trusted
process identity.

Inline text, duplicate checks and quality reports use the caller's own private
principal. File and directory operations use the process owner's existing
principal. An HTTP caller must match that owner before the host inspects a
path, scans a directory, reads a manifest, manages monitors or runs cleanup.
The same check applies to previews. A different mapped user can submit
inline text without acquiring access to the daemon's files.

Set `expand_neighbors: true` on `retrieve` or `query` to include adjacent
chunks from the same section and revision. Knowledge uses
`Legion::Data::Model::Apollo::Entry` for these reads and for duplicate checks.
The channel and chunk coordinates identify documents even when Apollo stores
their content type as an observation.

For newly indexed files the owner manifest supplies each current citation,
even when two documents share one stored chunk. Queries read the original
manifest and configured sibling manifests, up to `query.manifest_limit`
roots per source. They never walk those directories. Old rows without
receipts keep their available coordinates for ordinary queries.

Starting in 0.6.30, a file passage retains its exact case and spacing.
Knowledge verifies the stored text against its SHA-256 key before returning
it. Monitored roots can share identical passages. A file imported outside
the monitors also includes its root in the key so the receipt remains
discoverable even if another directory contains the same text. Inline
text keeps Apollo's existing duplicate checks.

Earlier file imports could share a single entry across variations in case
or spacing. Knowledge accepts a legacy receipt only at the original recorded
file, revision, section and chunk. If a shared passage is missing after
upgrading, run `ingest_file` for that file to record the exact passage.
There is no automatic corpus rebuild.

Use Apollo 0.4.57 or later for revision filtering in both tools. New file
chunks stay staged until the receipt is saved. Knowledge marks the visible
revision current and retains superseded evidence. A chunk cited by another
completed file stays available. Repeating the scan reconciles visibility
for the inspected files without requesting another embedding. A failed
publication conditionally restores the previous receipt without overwriting
a newer scan. A new page updates only its accepted IDs. Unchanged files
check those IDs for interrupted writes. Use a full reindex to reconcile
historical rows created before the service started tracking revisions.

Older Apollo services can still rank historical data. Knowledge makes one
lookup with room for older candidates and checks the returned citations
before taking `top_k`. This fallback can return fewer results and does not
change older Apollo clients' own searches. Set `query.source_entry_limit`
from 1 to 2048 to bound additional legacy candidates and the distinct entry
IDs considered for an explicit filename filter.

For an in-process freshness check, pass a frozen middleware identity to
`Legion::Extensions::Knowledge::Helpers::CorpusReceipts.current_sources?`
as `request_identity:`. Supply `sources:` as one to eight hashes with
`id`, `source_label`, `document_id`, `revision` and `digest`. The digest is
the lowercase SHA-256 hex digest of the full chunk content. The result is
true only if every citation still matches an authorized indexed revision
and its filename still resolves unambiguously for this owner.
Omitted or nil identity returns false. This check does no inference, returns
no text or paths and grants no separate approval to use a local reference.

For pending private draft verification, a trusted host may pass `spans:`
and a block to the same check. Each span carries the source `id`, a
zero-based UTF-8 byte `offset`, byte `length` and the excerpt's SHA-256
`digest`. Only after all full sources and spans pass does the block receive
the ordered excerpts. Each excerpt must contain 1 to 240 complete Unicode
characters. Both the source and span counts must fit `query.source_label_limit`
(1 to 8). Keep excerpts transient and private. No block runs on a mismatch.

Filtering and answer synthesis identify themselves as system work.
Retrieval metrics stay in the query response. Only an explicit rating
triggers a `knowledge.query_feedback` notification, which omits the
question, rating details, and entry IDs.

`quality_report` counts query events from `Legion::Data::Model::Apollo::AccessLog`
for the principal’s active chunks. `cleanup_orphans` previews changes by
default. With `dry_run: false` it rechecks the principal, source absence,
and current checkpoints before archiving entries in the selected directory.
Entries still cited elsewhere remain available. Cleanup stops when it cannot
verify all configured roots within the manifest limit.

## Dependencies

- `legion-data` 1.11.8 or later and `legion-settings` 1.4.5 or later
- `legion-apollo` 0.5.15 or later supplies the local policy check without starting the Apollo service
- `legion-cache`, `legion-crypt`, `legion-json`, `legion-logging`, `legion-transport`, `docx` and `sequel`
- `lex-apollo` (optional) provides chunk storage and vector retrieval
- `legion-llm` (optional) provides embeddings, relevance filtering and answer synthesis

A scan can inspect files without either plugin. Writing chunks requires both.

## License

MIT
