# Phase 1: Transactional Graph Storage

**Status:** Extension-installed `native-v1` storage and basic SQL APIs on PostgreSQL
18.7, with `chunk-v2` adjacency. This is an unreleased transactional baseline,
not an ISO GQL engine release.

[Phase 2h](phase_2h_node_labels_en.md) replaces the node row layout and format
with `native-v2`. The edge body, transaction paths and adjacency described
below still apply. Recreate databases using the earlier format.

## Storage format and protocol

### Confirmed requirements

The capacity target is graphs with hundreds of millions of nodes, subject to
available storage and hardware; this is a design requirement, not a tested
capacity claim. Numerical latency/throughput targets will be chosen after the
implementation supports meaningful comparisons with Neo4j and Apache AGE on
documented hardware, datasets, query semantics, durability settings and workloads.
Small Apple Container tests do not establish production-scale performance.
Node- and edge-level RLS is required for tenants sharing one graph. Development
on-disk compatibility is not required.

Adjacency uses entry-bounded chunks (at most 256 entries each), an ordered
per-neighborhood directory, a transactional mutable delta and explicit batch compaction.
Chunks contain compressed edge/neighbor ID pairs, never independent visibility
metadata. Every candidate must resolve to an authoritative edge and visible
endpoint through the invoker's SQL executor and statement snapshot.

One compaction statement publishes replacement chunks and retires only delta
versions in that same statement snapshot. Concurrent compactors serialize on
the graph metadata row, not a lock taken by every edge writer. Transient CTIDs
identify exactly those delta versions within this statement; an updated version
must not be retired by READ COMMITTED's concurrent-update recheck.
CTIDs are never persisted as graph identities. New delta inserts
outside that snapshot remain; concurrent deletions cannot resurrect an edge
because reads recheck the authority. Core MVCC retains old chunk/delta versions
for old snapshots, including standby cleanup horizons. Core transaction commit
and WAL make both directions and publication atomic; no custom transaction
ordering, pointer swap, reader pin or WAL resource manager is introduced.

Private derived topology must not expose other tenants' IDs. RLS-active reads
and non-owner reads use authoritative indexed SQL rather than raw chunks; this is an intentional
security/performance tradeoff. Ordinary owner/BYPASSRLS semantics remain those of
PostgreSQL. Compaction requires full, unfiltered graph visibility. Any
owner-executed cache-maintenance trigger is graph-local and owned by the
graph owner, never an extension-superuser definer API.

### Node/edge authority and bounded adjacency

`graph_node_am` and `graph_edge_am` use a dedicated routine and tuple-slot
implementation, not the core heap routine or a shallow callback copy.
`src/native/pg/` adapts PostgreSQL 18.7's `heapam.c`, `heapam_handler.c` and
`rewriteheap.c` under the PostgreSQL License. Independent integration code is MIT.
The build and runtime require audited PostgreSQL 18.7; upgrading requires
merging upstream changes and repeating acceptance, not merely relaxing the guard.

Pages retain PostgreSQL's standard header, line pointers, FSM/VM and heap MVCC
header. Tuple flag `0x0800`, outside PostgreSQL 18's attribute-count and
transaction masks, marks a native body. Command IDs, XIDs, MultiXacts, HOT
chains, freezing and SSI use the adapted heap state machine and core
header-only visibility/maintenance routines. Native tuple slots retain the
physical tuple and buffer pin and decode only the requested attribute prefix
for SQL and index expressions. Inlined datums with one-byte headers can
borrow the tuple's bytes for its lifetime, as in ordinary heap slots.
Other pass-by-reference values are copied into aligned slot-owned memory.
Slots with a fixed tuple descriptor check the column layout
once, but still validate each native frame they decode. Consumers that need a
whole heap tuple still get the full logical tuple. No relation descriptor or AM
pointer is swapped.

INSERT, COPY/multi-insert, speculative insertion and UPDATE encode the body
after core TOAST processing. UPDATE compares decoded logical attributes for
HOT/index maintenance; deletion supplies decoded attributes to core TOAST.
Large labels/properties use ordinary heap TOAST relations, not whole-record
externalization. CLUSTER and VACUUM FULL decode before logical sorting/reforming
and re-encode after re-TOASTing. Physical heap WAL records retain the native
body bytes and compatible MVCC header; recovery needs no custom rmgr or preload.

Each graph has separate node and edge relations. Outgoing `(source, id)` and
incoming `(target, id)` B-tree indexes include the opposite endpoint and support
authoritative reads and rebuilding chunks. The edge tuple remains authoritative.
Property-only updates do not maintain topology.

`_adj_base` keys are `(node_id, incoming, upper_id)`. Each directory entry owns
IDs above its predecessor's bound through its own inclusive bound; the first
lower bound is zero. The first entry at or above a dirty edge ID identifies
its chunk. If none exists, use a virtual empty tail ending at the maximum graph
ID. Empty chunks may be removed; the next entry then owns the widened interval.
A high-degree node spans bounded chunks instead of one graph-sized array.
Global ID gaps do not force separate chunks.

Payloads retain the `PGA1` header, unsigned base-128 entry count, then positive
edge-ID deltas and neighbor IDs. Entries are sorted by edge ID; decoding rejects
malformed, overflowing, noncanonical or trailing bytes. Encoding is independent
of host byte order. No compression ratio or performance advantage is claimed.

`_adj_delta` keys are `(node_id, incoming, edge_id)`, without a global-ID bucket.
It has one current MVCC row per directional edge entry and records
insertion/deletion. A graph-local AFTER trigger maintains both directions,
including permitted direct SQL. Readers deduplicate base/delta candidates by
edge identity and recheck the authority. Empty replacement chunks are deleted.
`_graph.generation` identifies compaction batches for inspection, not commit order
or visibility. Old versions are physically reclaimed only by normal VACUUM.

`gql.compact(p_graph, p_max_chunks DEFAULT 128)` processes at most the specified
number of dirty neighborhoods (`1..65536`) and returns a bigint work-item count.
Each item combines at most two adjacent old chunks (512 entries) and the first
256 delta versions within their interval. It rechecks at most 768 candidate
pairs against authoritative edges, sorts survivors, and publishes at most three
256-entry chunks. Intermediate bounds use actual last IDs; the last chunk
retains the selected interval's upper bound. Obsolete directory entries and
exact selected delta versions retire in the same statement.

Recursive keyset seeks choose distinct dirty neighborhoods without scanning
every delta entry of a high-degree node. Rebuilding does not scan all
authoritative edges in the interval: only old-chunk and selected-delta candidates
are considered; unselected delta remains overlaid. These are entry/work-item
bounds, not latency or total physical-I/O guarantees. Local merging does not
guarantee globally minimal chunk counts after arbitrary churn.

Run compaction repeatedly until it returns zero to drain the current backlog.
There is no automatic background compactor: without maintenance, delta/tombstone
storage grows. Long snapshots can retain retired versions after successful
compaction. `native-v1` replaces the unreleased heap-adapter layouts; recreate
development databases rather than attempting an in-place upgrade. The
`chunk-v2` directory algorithm and `PGA1` adjacency payload are retained.

**Native node/edge records, Table AM integration and bounded adjacency are
implemented.** This remains a transactional baseline, not a GQL engine,
production-readiness or measured storage/performance advantage. Standard MVCC
header overhead and logical-materialization cost remain. Future page/MVCC
changes must reopen the [review](design_review_en.md) gates.

| Gate | `native-v1` decision |
| --- | --- |
| R1: Visibility | Native node/edge MVCC headers are the authority; the adapted PostgreSQL heap state machine preserves command IDs, subtransactions, freezing and MultiXacts |
| R2: Publication/reclamation | One SQL statement publishes chunks and retires its snapshot's delta; transaction commit, core WAL/MVCC and VACUUM supply atomicity and cleanup horizons |
| R3: SSI | SQL executor/index scans read private chunks/delta or authoritative edges, including empty incoming/outgoing reads; both-direction delta writes participate in core SSI |
| R4: Identity/integrity | Per-graph schemas, shared ID allocator/registry, node-only foreign keys, ordered endpoint locks, RESTRICT node deletion |
| R5: Authorization | Invoker ACLs and node/edge RLS; private default-deny adjacency; graph-owner-only cache trigger and unfiltered compaction |
| R6: Lifecycle | User-owned schema objects with normal dependencies and dump ordering; no extension-member data catalog needing config-dump registration |
| R7/R8: API/resources | Typed SQL columns and bounded directed walks; not GQL syntax or path semantics |
| R9: Acceptance | Oracle comparisons, concurrency and recovery cases; no performance advantage claimed |

### Record-body codecs and supported boundary

`src/record.c` supplies these stored bodies:

| Kind/version | Body |
| --- | --- |
| Node `0x31` | Tag, 8-byte ID, `text[]` labels datum, JSONB datum |
| Edge `0x22` | Tag, 8-byte ID, 8-byte source, 8-byte target, text label datum, JSONB datum |
| Node `0x41`, edge `0x32` | Same node and edge fields, with a `gql.property_map` datum instead of JSONB |
| Edge `0x42` | Typed edge fields with a one-byte orientation flag after the endpoint IDs (`0` undirected, `1` directed) |
| Node `0x51`, edge `0x52` | Typed fields plus a 16-byte incarnation UUID before the label datum; edges keep the orientation byte |

JSONB remains the default for direct SQL creation APIs. The typed layouts
are available for native tables declared in SQL and
[typed open graphs](phase_2g_property_types_en.md#typed-open-graphs).
The property column retains regular PostgreSQL MVCC, TOAST, and column
permissions. No companion JSONB column or dual writes are needed.

IDs are positive signed-64-bit values in big-endian order. Datums retain
PostgreSQL varlena headers, shortened to one byte when possible; there is no
per-field alignment padding or stored SQL `kind` text. Stored fields may be
inline, compressed, or ordinary on-disk TOAST references. Indirect/expanded
pointers are rejected. Decode views borrow potentially unaligned bytes; the
native decoder copies datums with four-byte or external headers before SQL access.

The reader checks frame bounds, kind/version, ID ranges, datum headers and exact
consumption. This is **not a full JSONB validator**: datums originate from
PostgreSQL and its toaster, not arbitrary untrusted binary input. No SQL
decoder for arbitrary native record bodies is installed. The original inline-only `0x11/0x12`
codec remains a typed-input regression fixture; it rejects external/compressed
datums and checks the top-level JSONB object header.

The separate typed scalar codec preserves Boolean, signed 32-bit `INTEGER`,
finite binary64 `FLOAT`, and length-delimited UTF-8 `STRING`. Its type tag
distinguishes integer zero from `FLOAT` zero; the binary64 payload preserves
the sign bit. The string payload can contain U+0000. The optional typed graph
layout uses this codec in sorted property map frames; the default layout
still uses JSONB. Map v1 requires a scalar payload in every entry. Map v2
uses a one-byte marker for an explicit NULL and is emitted only when
at least one such entry exists.

Unlike the adjacency codec, varlena and JSONB internals are PostgreSQL-major-
and architecture-dependent. This is not a portable interchange format. The
standalone body codec does not own visibility: the surrounding native
MVCC header and Table AM supply it.

The logical column layout is fixed. An extension-owned `ddl_command_end` event
trigger rejects incompatible column addition, deletion, rename and type changes;
the companion `ddl_command_start` trigger rejects conversions into a native AM,
including `SET ACCESS METHOD DEFAULT` when the default is native;
read/write paths also validate descriptors. Indexes, policies, grants, relation/
schema renames, VACUUM and supported rewrites retain normal behavior. Changing
the table AM is unsupported. Do not disable the layout trigger.
Native row mutations/rewrite work at every `wal_level`. While a native table is
logically logged (`wal_level = logical`), new row versions are stored and
WAL-logged in the standard heap layout instead of the compact native body, so
logical decoding reads graph inserts, updates (including TOAST) and deletes as
ordinary heap tuples; deletes and updates log the replica identity from the
decoded old row. Readers accept both layouts, so rows written under either
setting stay readable and updatable after `wal_level` changes. Decoded output
is checked with `test_decoding`; applying it on a logical replication subscriber
is not yet validated.

## Graph ownership and identity

`gql.create_graph(graph_name text)` creates a new schema owned by its caller.
The name is case-sensitive, nonempty, and at most `max_identifier_length` bytes.
An existing schema is an error, never silently adopted. PostgreSQL enforces
database CREATE privileges and reserved-name restrictions.

The schema contains `_graph` (one `gql.storage_version` row and generation),
`_ids` (permanent ID reservations and entity kinds), `id_seq`, `nodes`, `edges`,
`_adj_base`, `_adj_delta`, and the local `_record_adjacency()` trigger function.
`gql.graphs` discovers
marked schemas from PostgreSQL catalogs; opening one checks its metadata version,
expected relations, AMs, persistence and shared-metadata RLS flags under relation locks.
There is no separately cached graph registry to become stale after schema DDL.
For graphs created through [GQL DDL](phase_2_graph_ddl_en.md), `graph_name` is the
decoded name and `storage_schema` is the name to pass to this storage API.

The SQL entity key is **(graph, graphid)**. Equal numbers in different graphs are
different entities. All endpoint arguments resolve in the selected graph;
the scalar ID does not carry the originating graph. There is no global graph UUID.
Schema renaming changes the graph's SQL name, not its stored entity IDs.

Nodes and edges share a positive bigint sequence and `_ids` primary key.
Generated kind columns and foreign keys prevent a node reservation from being
used by an edge. Committed reservations remain after deletion, preventing reuse.
An insert trigger also requires the reservation's 128-bit random token to match
the current backend transaction (including its subtransactions), so permitted direct SQL cannot
resurrect a deleted committed ID. Reserve and insert within one transaction;
IDs not yet committed may be deleted/reinserted in that same transaction.
In `native-typed-v3`, a fresh `_incarnation` UUID distinguishes each insertion,
even when it reuses a reserved ID. SQL insertion ignores an explicit UUID;
ordinary updates and native rewrites retain the stored UUID. The column is not
part of the existing SQL element snapshots or a GQL reference by itself.
Non-owner `_ids` SELECT policies expose only the current transaction's
reservations, not committed entity/history IDs, even with broad table grants.
The token is generated with PostgreSQL's strong random source, retained across
subtransactions, and invalidated on commit, abort or prepare. Read checks do not
allocate an XID or generate a token, including on standby. The token expresses
reservation origin, not row visibility: core MVCC remains authoritative.
Unlike raw 32-bit `xmin`, it does not depend on frozen XID values or their reuse;
logical restore preserves old tokens without making them current reservations.
Writers can INSERT `_ids` with RETURNING, then insert the entity in the same
transaction; the APIs do this automatically.
Allocation gaps after rollback, failed writes or crashes are normal; clients must
not publish uncommitted IDs as durable identities. The sequence does not cycle;
exhaustion raises PostgreSQL `2200H`. The reservation history currently grows
until the entire graph is dropped.

An edge's endpoints reference only this graph's node table. `create_edge` locks
both visible nodes in ascending ID order with `FOR KEY SHARE`, locking a self-loop node
once, before reserving an ID. An invoker BEFORE trigger repeats the endpoint
check for direct INSERT, so PostgreSQL's RLS-bypassing foreign-key checks cannot
be used to link hidden endpoints. The foreign keys remain the integrity authority,
including for permitted direct SQL. Deleting a referenced node is RESTRICT,
not cascade. IDs and endpoints are immutable; properties can be replaced.
Deadlocks and serialization failures are surfaced for caller-level retry.

## SQL API

All functions live in `gql`. Graph names are `text`; IDs use `gql.graphid`.
Properties are non-null JSONB objects, labels are nonempty text.

| Function | Result |
| --- | --- |
| `create_graph(p_graph)` | `void`; transactional schema creation |
| `drop_graph(p_graph)` | `void`; **DROP SCHEMA CASCADE**, including all contents and dependent objects; requires ownership |
| `create_node(p_graph, p_properties DEFAULT jsonb_build_object())` | Allocated node ID |
| `create_edge(p_graph, p_source, p_target, p_label, p_properties DEFAULT jsonb_build_object())` | Allocated edge ID |
| `delete_node(p_graph, p_id)` / `delete_edge(p_graph, p_id)` | Whether a live entity was deleted |
| `set_properties(p_graph, p_id, p_properties)` | Whether a live entity was updated; replaces, not merges, the object |
| `nodes(p_graph)` | `(id graphid, properties jsonb)` |
| `edges(p_graph)` | `(id graphid, source graphid, target graphid, label text, properties jsonb)` |
| `walk(p_graph, p_start, p_max_hops, p_direction DEFAULT 'out', p_max_results DEFAULT 100000)` | `(depth integer, node_id graphid, edge_ids graphid[])` |
| `compact(p_graph, p_max_chunks DEFAULT 128)` | Number of bounded dirty-neighborhood work items processed; requires graph ownership and unfiltered visibility |

```sql
CREATE EXTENSION pg_gql;
SELECT gql.create_graph('example');
SELECT gql.create_node('example', jsonb_build_object('name', 'one'));
SELECT gql.create_node('example', jsonb_build_object('name', 'two'));
SELECT gql.create_edge('example', '1', '2', 'LINK');
SELECT depth, node_id, edge_ids
FROM gql.walk('example', '1', 3) ORDER BY depth, edge_ids;
SELECT gql.compact('example');
```

`edges` requires a visible edge and both visible endpoints. Walks include zero
hops only for a visible starting node and never traverse an invisible intermediate
node or edge. Hop limits are
`0..3`, directions `out`/`in`; repeated nodes/edges and parallel edges are allowed.
An edge ID is not a starting node. Results have no implicit ordering. This is
the reference oracle's walk contract, not shortest-path/trail/GQL semantics.
JSON null and missing properties retain SQL/JSONB distinctions.

Readers are STABLE, use the statement's snapshot, and are opaque function scans
to the outer planner. A mutation elsewhere in the same SQL command does not
become visible to that snapshot; subsequent commands see own writes. Mutations
are VOLATILE. READ COMMITTED, REPEATABLE READ, SERIALIZABLE and SAVEPOINT/rollback
use normal PostgreSQL behavior; there is no silent retry.

`max_results` accepts `1..1000000`, counts the zero-hop row, and raises `54000`
on the first excess row rather than returning a truncated result. Function
results are materialized before being exposed. PostgreSQL executor/tuplestore
memory accounting, `work_mem` spilling, `temp_file_limit`, cancellation,
`lock_timeout`, and `statement_timeout` apply. The limit bounds returned walk
rows, not graph size, planning work, or all possible intermediate memory.

Null required arguments raise `22004`; invalid values raise `22023`. Missing
graphs/relations and denied privileges retain PostgreSQL errors. Invalid
endpoints raise `23503`; referenced-node RESTRICT raises `23001`. Missing valid
entity IDs return false from delete/property updates, not from invalid inputs.
Direct inserts with an old or wrong-kind reservation raise `23505`.
Unsupported layouts/metadata raise `55000`. RLS on `_graph`, identity changes and
TRUNCATE raise `0A000`; filtered/non-owner compaction raises `42501`.
Malformed compressed chunks raise `22P03`.

## Privileges

Public graph APIs execute as invoker; none is SECURITY DEFINER.
An administrator grants `USAGE ON SCHEMA gql` to intended callers.
The metadata-only `gql.graphs` view has PUBLIC SELECT, not graph-data privileges.
Opening a graph requires USAGE on its schema and table-level SELECT on `_graph`,
`nodes` and `edges`. Writers additionally need SELECT/INSERT on `_ids`.
The mutation statements enforce additional ordinary privileges.
All names are quoted, values are bound, and the trusted search path places
`pg_temp` last. DDL/ACL changes are resolved again rather than hidden by a graph
plan cache. A caller cannot drop a graph it does not own.

For existing roles `app_reader` and `app_writer`, grant from an administrator
and the graph owner as appropriate:

```sql
GRANT USAGE ON SCHEMA gql TO app_reader, app_writer;
GRANT USAGE ON SCHEMA example TO app_reader, app_writer;
GRANT SELECT ON example._graph, example.nodes, example.edges TO app_reader, app_writer;
GRANT SELECT ON example._ids TO app_writer;
GRANT INSERT ON example._ids, example.nodes, example.edges TO app_writer;
GRANT UPDATE (properties) ON example.nodes, example.edges TO app_writer;
GRANT UPDATE (id) ON example.nodes TO app_writer;
GRANT DELETE ON example.nodes, example.edges TO app_writer;
GRANT USAGE ON SEQUENCE example.id_seq TO app_writer;
```

`UPDATE (id)` permits the explicit endpoint key-share locks; the identity trigger
still prohibits changing that ID. Do not grant application writers mutation
rights on `_graph`, or UPDATE/DELETE on `_ids`. Graph owners and superusers are
trusted administrators, not isolated from their own DDL.
Column-only read grants are not supported.

Enable RLS and define appropriate policies on **both** entity tables for a shared
graph. For example, when database roles identify tenants:

```sql
ALTER TABLE example.nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE example.edges ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_nodes ON example.nodes
    USING (properties->>'tenant' = current_user)
    WITH CHECK (properties->>'tenant' = current_user);
CREATE POLICY tenant_edges ON example.edges
    USING (properties->>'tenant' = current_user)
    WITH CHECK (properties->>'tenant' = current_user);
```

SELECT, INSERT/WITH CHECK, UPDATE and DELETE use PostgreSQL policies; FORCE RLS,
owner/BYPASSRLS exceptions, restrictive policies and `row_security=off` retain
core semantics. API mutation checks apply to the mutated entity table; policies
on both tables must express the intended tenancy model. Pure graph-ID comparison
aliases retain core int8 LEAKPROOF behavior so indexed ID conditions can be used
under RLS; validating input/cast functions are not marked leakproof.

**RLS has a performance cost:** policies and visible-endpoint checks add work,
can restrict predicate pushdown, and active RLS uses indexed authoritative SQL
instead of compressed adjacency. Benchmark RLS-on and RLS-off separately with
equivalent access semantics, never disable policies as an invisible optimization.
See the [controlled read benchmark](phase_2r_rls_benchmark_en.md) for a measured example.
RLS does not eliminate PostgreSQL constraint/sequence/timing side channels.

Private adjacency tables have default-deny RLS even if SELECT is broadly granted.
Do not grant their mutation privileges or alter their policies. The local
`_record_adjacency()` SECURITY DEFINER trigger runs only as the graph owner and
can maintain derived topology, not authorize entity mutations. Its PUBLIC
EXECUTE privilege is revoked; entity policies run as the original invoker before
the AFTER trigger. Preserve schema/function ownership together.
RLS on the shared `_graph` format marker is unsupported, not silently bypassed.

## Maintenance, recovery, and compatibility

Normal VACUUM/FREEZE/ANALYZE, REINDEX, CLUSTER, TOAST, property indexes and schema
rename are supported while the fixed columns, constraints, triggers and AMs
remain intact. Adding/removing columns and AM conversion are rejected. Structural replacement,
constraint/trigger removal, relation renaming and sequence reset are not supported
graph-management operations. TRUNCATE is explicitly rejected. Drop and recreate
the graph to reset its identity namespace.

The ID registry grows even when the live graph stays small. New graphs
set a base autoanalyze threshold of 1,000 modifications on `_ids` only.
With PG18 defaults, this avoids a tiny-table autoanalyze that can lead to
a cached sequential foreign-key check during a later write burst. The
analyze scale factor, automatic vacuuming and server-wide settings are
unchanged.

Existing graphs and restores retain their own settings. Owners can apply
the same threshold with
`ALTER TABLE graph_name._ids SET (autovacuum_analyze_threshold = 1000)` or
return to the server setting with `RESET (autovacuum_analyze_threshold)`.
Manual `ANALYZE` or `VACUUM` on a tiny registry can still lead to a cached
sequential check. If writes slow down after the registry grows,
`ANALYZE graph_name._ids` refreshes the plan without removing entries or
changing constraints. See the [write benchmark](engine_comparison_en.md#diagnosing-saturated-pggql-writes).

Graph relations are user objects, not extension members created during extension
installation. `pg_dump` includes their metadata, reservations, sequence state,
data, ACLs and constraints with ordinary dependency ordering. Restore roles
before restoring an ownership-bearing dump, as with other PostgreSQL objects.
`DROP EXTENSION` is blocked by live graph dependencies unless CASCADE is explicit;
CASCADE can destroy graph relations. No event trigger or core catalog change is
needed for cleanup or discovery.

The module uses only core heap/B-tree/sequence WAL; there is no custom rmgr and
no `shared_preload_libraries` requirement. Install the same extension binary on
every server before querying restored or physically replicated graphs. The TAP
suite exercises process-crash replay before/after compaction commit, logical restore, `pg_basebackup`, hot-standby
reads and promotion, and archive PITR to a named point before an edge replacement,
checking both directions, toasted properties and RLS. It does not simulate power loss
or validate a logical replication subscriber; it does check `test_decoding`
output for native inserts, TOAST updates, rollback and deletes at
`wal_level = logical`, crash recovery of those rows, and their reads and
updates after switching back to `replica`.

`storage` compares all 24 start/direction/hop combinations to the independent
oracle and covers ID exhaustion, rollback, resource limits and maintenance.
`storage_acl` covers non-superuser grants/revokes and temporary-type shadowing.
`storage_rls` covers tenants, hidden intermediate/endpoints, direct writes,
WITH CHECK, policy/role changes, FORCE/BYPASSRLS, private caches/reservations and
indexed ID conditions. `storage_adjacency` covers the codec, bounded batches,
sparse-ID density, three-way splits, adjacent-chunk merging, rollback,
empty-chunk retirement and maximum 64-bit IDs.
`storage_record` covers internal body round trips, short-header boundaries,
unaligned views, toasted inputs, invalid typed values and malformed frame
boundaries/headers; it does not exercise a native Table AM.
`storage_native` inspects physical frames, freezing and TOAST ownership, with
COPY, direct native-slot INSERT/RETURNING, HOT/non-HOT updates, speculative writes,
external deletion, concurrent/expression indexes, CLUSTER/VACUUM FULL,
bitmap/TID/sample scans, parallel workers, JIT and incompatible DDL rejection.
Native isolation specs cover endpoint races at all three isolation levels, old
snapshots across VACUUM, SSI phantoms, reverse endpoints and concurrent self-loops.
Compaction schedules add old-reader retention, publication/rollback, concurrent
deletion, competing compactors, arrivals while publication is blocked, and
preserving a delta version overwritten after the compaction snapshot.
`storage_chunk_directory` adds split/merge retention across old snapshots and
VACUUM, and late inserts while split publication is blocked. Recovery also
checks uncommitted/committed directory splits, logical restore and standby merging.
`storage_native_speculative` forces a post-precheck unique-index conflict and
verifies native speculative abort/retry with no leaked TOAST rows.
These run alongside the original reference
suites through `make test` in Apple Container.

Version `0.1.0` is unreleased: recreate development databases after installation
script changes. No extension upgrade script, `pg_upgrade` path, cross-major ABI,
custom-format compatibility, performance target, typed GQL properties, graph
value types, parser, or Custom Scan support is promised by this milestone.
