# Architecture Design Review

**Date:** 2026-11-18  
**Scope:** Both language versions of the architecture draft, version 1.0  
**Original verdict:** The architectural direction is reasonable, but storage implementation
with new physical layouts should not start until the P1 design gates below are resolved.

The English and Japanese drafts are substantively equivalent. Both correctly
distinguish target syntax from implemented features, avoid assuming that Table
AMs automatically supply MVCC, and recognize the SQL parser integration boundary.
The installed `native-v1` now provides dedicated physical record bodies, and
Phase 2a provides a first experimental pattern/filter/projection IR. The full
GQL shared IR remains a target. These are not validated performance or
standards-conformance claims. The scoped resolutions appear below.

The original "approved baseline" wording contradicted the draft's actual
readiness. Both drafts now identify themselves as drafts; section 15 records the
gates without silently choosing a storage algorithm.

P1 means a correctness or recoverability contract must be specified before the
affected implementation. P2 means an API, scope, or acceptance decision is
required before that feature is implemented or claimed.

## Findings

### R1 — P1: `xmin`/`xmax` alone do not define adjacency visibility

**Design:** Sections 5.1, 6.1, 7.1.

The delta sketch contains transaction IDs, while the base sketch has no visibility
metadata. It does not specify whether adjacency entries own MVCC state or are
candidates that must resolve to a visible authoritative edge version. A merge
based only on transaction-ID ordering would return incorrect results for
uncommitted/aborted transactions, own-command visibility, subtransactions, and
long-lived snapshots.

**Required decision:** Specify the authoritative record and snapshot recheck
contract. If adjacency owns visibility, define transaction status, command IDs,
subtransactions, updates, freezing/wraparound, and any MultiXact use. If edge
tuples own it, define stable-ID-to-version resolution and its read cost. Test
same-command and later-command reads, SAVEPOINT rollback, aborted deletion,
old snapshots, and freezing before choosing the layout.

### R2 — P1: Compaction publication and reclamation have no protocol

**Design:** Sections 6.1–6.3, 7.4.

"Snapshot-aware merge" does not prevent a writer from appending to an old delta
after a compactor's cutoff, nor prevent a reader from using a reclaimed base
segment. Independently updated edge/outgoing/incoming pages also require an
explicit crash-recovery and publication sequence.

**Required decision:** Define generations, the writer handover/cutoff, reader
pinning, lock order, durable publication, deduplication by edge identity, and
retirement rules respecting PostgreSQL cleanup horizons and standby readers.
Account for standard page layout and the `MAX_GENERIC_XLOG_PAGES` limit; one
Generic WAL record is not an unlimited multi-page transaction [2]. Inject crashes
before/after publication and interleave inserts/deletes with compaction. Compare
both traversal directions to an authoritative edge scan under old/new snapshots.

### R3 — P1: Custom traversal does not inherit SERIALIZABLE protection

**Design:** Sections 7.2, 8.2, 9.2.

A Custom Scan reading adjacency buffers directly need not pass through the
ordinary index scan paths. The index AM's automatic coarse predicate locking is
not proof that this separate path detects empty-neighborhood phantoms [3].

**Required decision:** Map every traversal read and graph write to PostgreSQL
SSI read/write conflict checks, including negative reads and incoming scans.
Begin with correctly wired coarse relation-level predicate locking if needed,
then refine it. Add isolation permutations for write skew and an insertion into
a previously empty adjacency range; require serialization failures where the
history cannot be serialized. Reject unsupported isolation modes explicitly
rather than claiming compatibility.

### R4 — P1: Graph identity and endpoint locking remain ambiguous

**Design:** Sections 4.1–4.3, 6.3, 7.2.

Entity IDs are unique "within a graph", but the conceptual tables have no graph
membership column or specified per-graph relation ownership. A snapshot check
that an endpoint exists is insufficient when another transaction can delete it
before edge insertion commits.

**Required decision:** Separate graph identity from entity `graphid`; choose
per-graph relations or composite graph/entity keys and prevent cross-graph
endpoints. Define ID allocation, reuse, and exhaustion. Specify endpoint locking,
node deletion (`RESTRICT` or cascade), endpoint updates, and deterministic lock
ordering, including self-loops. Test delete-versus-insert races, reverse endpoint
orders, parallel edges, and cross-graph references under all supported isolation
levels.

### R5 — P1: Authorization is missing from native execution

**Design:** Sections 4.2, 7.3, 8.2, 9.2.

A SQL function's permission to execute does not establish access to every graph,
property, or backing relation. Direct graph operators can bypass SQL's usual
privilege and row-security checks unless those checks are designed in.

**Required decision:** Define graph ownership, schema access, graph/relation
ACLs, and correctly enforced node/edge RLS for tenants sharing one graph.
RLS support is now required; rejecting all RLS-enabled entity tables is not a
product-complete disposition.
Specify invoker execution, safe name resolution, parameter binding, and plan
invalidation after ACL/schema changes. Test allowed and denied access through
both SQL and GQL paths with non-superuser roles. This is a missing design
contract, not a claim of an exploitable bug in the current bootstrap.

### R6 — P1: Catalog lifetime and restore behavior are unspecified

**Design:** Sections 4.2, 7.4, 10.

An extension cannot add arbitrary PostgreSQL core system catalogs as a normal
extension-only operation. Extension-owned metadata tables, dependency records,
and user graph relations need a concrete lifecycle. Ordinary extension member
table contents are not automatically included as user configuration data by
`pg_dump` [4].

**Required decision:** Define metadata relations, OID versus logical-ID usage,
catalog cache invalidation, and dependencies for graph objects and backing
relations. Specify DROP/ALTER/TRUNCATE, table rewrites, REINDEX, dump/restore
ordering and configuration-data registration where applicable, extension
updates, and `pg_upgrade`/on-disk format policy. Validate logical dump/restore in
addition to physical backup/PITR; neither substitutes for the other. Custom WAL
also requires a deployment/rollback policy: the module must stay preloaded while
its WAL can still be replayed [5].

### R7 — P2: The proposed SQL and query API are not implementable contracts yet

**Design:** Sections 4.3, 8.1–8.3.

`graphid PRIMARY KEY` requires defined equality/ordering and a B-tree operator
class, not just a new scalar type [6]. `gql.query(...)` has no parameter types,
graph selection, result shape, error behavior, or SQL planner boundary.

**Required decision:** Specify scalar binary/text representation, operators,
casts, operator classes, and ID scope. Define typed query parameters and SQL
result columns, snapshot/volatility behavior, and whether initial function-based
execution is opaque to the outer SQL planner. Use an explicit supported-feature
matrix; do not infer ISO GQL conformance from the illustrative query.

### R8 — P2: Path semantics and resource bounds need executable rules

**Design:** Sections 8.1, 9.1–9.2, 11.1.

Naming path modes and shortest-path operators does not settle zero-length
matches, repeated edges/vertices, cycle behavior, shortest-path ties, duplicate
rows, or NULL versus missing properties. Unbounded walk enumeration on cyclic
graphs can be nonterminating; bounded paths can still exhaust memory.

**Required decision:** Specify these rules per supported GQL feature and preserve
them in the IR. Define cancellation points, `statement_timeout`, memory
accounting/spill or explicit resource errors, and cleanup on ERROR. Do not
silently truncate results to enforce a limit. Add cyclic, zero-hop, tie, and
resource-exhaustion cases as each operator is introduced.

### R9 — P2: Phase 1 is too large to serve as the first integration milestone

**Design:** Sections 10–13.

The first phase combines two Table AMs, a new visibility mechanism, adjacency,
WAL, and traversal before establishing build/support boundaries. Recovery is a
phase-1 requirement in section 12 but replication/PITR appears mainly in phase
3. There are also no measurable performance thresholds yet.

**Required decision:** Add phase 0 for PostgreSQL 18, PGXS packaging, and Apple
Container regression execution. Within phase 1, use a heap-backed SQL reference
model as a correctness oracle, not as a replacement architecture; introduce
isolation and TAP recovery tests with the first storage mutations. Gate backup,
PITR, and physical replication claims on tests at that point. Define workloads,
hardware, PostgreSQL settings, dataset scale, SQL baseline, and numerical
thresholds before claiming a performance advantage.

## Immediate disposition

The repository includes [graph IDs](phase_1a_graphid_en.md), the independent
[SQL oracle](phase_1b_reference_en.md), and extension-installed
[native-v1 transactional storage](phase_1_storage_en.md). The storage contract
records a scoped resolution for R1–R6: dedicated native AMs, heap-compatible
pages/MVCC headers, adapted PostgreSQL 18.7 transaction paths, authoritative
edge tuples, bounded compressed chunks/delta, single-statement batch publication,
SQL SSI, per-graph schemas and ID allocation, invoker ACLs and node/edge RLS,
private derived topology/reservations, and normal user-object dependencies.
It also defines typed SQL APIs, snapshot behavior, and explicit walk resource
errors for R7/R8. Native suites exercise oracle equivalence, permissions,
concurrent compaction, crash replay before/after publication commit,
logical/physical restore, hot standby, promotion, PITR and row security.

Native bodies, slots, TOAST, index build and tuple rewrite are integrated and
have native-format acceptance coverage. This baseline retains standard page/MVCC
headers and physical heap WAL. It requires PostgreSQL 18.7, fixed column layouts,
and no AM conversion; at `wal_level = logical` native rows use the standard heap
tuple layout so logical decoding can read them.
R1–R6 must be reopened for further page/MVCC changes, direct-buffer Custom Scan or
custom WAL implementation. The findings above remain the target-architecture review,
not claims that the heap oracle alone validates the installed format.
[Phase 2a](phase_2a_query_en.md) supplies a scoped R7/R8 contract for read-only
node/one-hop MATCH: named parameters, typed SQL results, invoker snapshots/RLS,
multiset/self-loop/null rules, explicit limits and spill/cancellation coverage.
[Phase 2b](phase_2b_paths_en.md) defines bounded quantified endpoint matching:
explicit WALK/TRAIL/ACYCLIC, zero-hop and duplicate rules, independent prefix/output
ceilings, per-hop RLS, spill/cancellation and multi-hop snapshot acceptance.
[Phase 2c](phase_2c_path_metadata_en.md) adds named-path length/ordered-ID contracts,
strict scalar/array typing, visited-array reuse and complete-array RLS/snapshot cases.
[Phase 2d](phase_2d_shortest_en.md) defines bounded unweighted pairwise ALL/ANY SHORTEST,
minimum-tie/post-selection WHERE rules, unchanged prefix accounting and
hidden-shortcut/old-snapshot acceptance using enumeration and spillable sorting.
[Phase 2e](phase_2e_mutations_en.md) adds a VOLATILE fixed-pattern mutation boundary:
invoker SET/REMOVE/DELETE, typed RETURN, actual-affected/output bounds, atomic
error cleanup, hidden-endpoint RLS and concurrent-update recheck/serialization cases.
[Phase 2f](phase_2f_insert_en.md) adds single-node and ID-anchored edge INSERT
using native reservations, endpoint locks, INSERT/SELECT RLS and typed RETURN.
[Phase 2g](phase_2g_property_types_en.md) adds strict scalar property casts
and numeric node predicates, without type declarations or a typed storage layout.
[Phase 2h](phase_2h_node_labels_en.md) adds native node labels, invoker-visible
matching and label projections; `native-v2` changes the node format, not the
adjacency or edge formats.
[Phase 2i](phase_2i_property_constraints_en.md) adds native CHECK declarations
for stored properties, with write-time enforcement, native validation locks
and dump/restore, while keeping the JSONB layout and invoker authorization.
[Phase 2j](phase_2j_fixed_paths_en.md) adds fixed multi-hop reads, testing
complete-path RLS, repeated bindings and stable snapshots with ordinary SQL joins.
Full GQL semantics/conformance, path/group values, unbounded/weighted search,
and general pattern writes remain open.
R9 now records the hundred-million-node
design requirement and defers numerical performance targets until meaningful
Neo4j/Apache AGE comparisons on specified hardware. No such capacity or
performance advantage is claimed as measured.

Project-owned code and documentation default to MIT. PostgreSQL-derived
implementation code must retain its PostgreSQL License and upstream notices;
see [NOTICE](../NOTICE). The adapted PostgreSQL 18.7 source under
`src/native/pg/` retains its original notices and license; independent integration
remains MIT. PostgreSQL's permissive license does not itself require independently
written extensions to adopt it [7, 8]. Review third-party parser/library licenses
separately.

## Sources

1. [PostgreSQL 18: Table Access Method Interface](https://www.postgresql.org/docs/18/tableam.html)
2. [PostgreSQL 18: Generic WAL Records](https://www.postgresql.org/docs/18/generic-wal.html)
3. [PostgreSQL 18: Index Locking Considerations](https://www.postgresql.org/docs/18/index-locking.html)
4. [PostgreSQL 18: Packaging Related Objects into an Extension](https://www.postgresql.org/docs/18/extend-extensions.html)
5. [PostgreSQL 18: Custom WAL Resource Managers](https://www.postgresql.org/docs/18/custom-rmgr.html)
6. [PostgreSQL 18: Interfacing Extensions to Indexes](https://www.postgresql.org/docs/18/xindex.html)
7. [PostgreSQL: License](https://www.postgresql.org/about/licence/)
8. [OSI: PostgreSQL License template](https://opensource.org/license/postgresql)
