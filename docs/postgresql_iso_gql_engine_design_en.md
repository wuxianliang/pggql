# PostgreSQL-Native ISO GQL Engine: Architecture and Design

**Version:** 1.0 (architecture draft; implementation gates remain open)  
**Date:** 2026-11-18  
**Scope:** A PostgreSQL extension providing a native graph engine optimized for high-frequency reads and writes

## 1. Executive Summary

This design adds first-class graph processing with ISO GQL (ISO/IEC 39075:2024) support to PostgreSQL. The proposed system comprises dedicated node and edge Table Access Methods (Table AMs), a mutable adjacency index, a GQL parser and semantic analyzer, a graph-aware cost-based optimizer, and graph execution operators.

**Core principle:** Integrate with PostgreSQL's existing MVCC, WAL, locking, backup, and point-in-time recovery (PITR) infrastructure. Rather than relying on a read-optimized, static CSR alone, combine mutable adjacency storage with efficient multi-hop traversal. ISO GQL and outer PostgreSQL SQL share a Graph Relational intermediate representation (IR) and execution engine.

This is a **target architecture specification**. SQL syntax, data types, access methods, and operators shown here are proposals, not functionality currently available in standard PostgreSQL.

The [design review](design_review_en.md) records unresolved implementation gates.
The current repository provides extension packaging, `gql.version()`, the
[`gql.graphid` type](phase_1a_graphid_en.md), and
[native transactional storage](phase_1_storage_en.md): per-graph schemas,
allocation, dedicated native-record node/edge AMs, bounded `chunk-v2` adjacency/delta,
batch compaction, node/edge RLS and typed SQL APIs.
The independent [SQL reference model](phase_1b_reference_en.md) remains test-only.
The AMs use standard pages/MVCC headers, adapted PostgreSQL 18.7 transaction
paths, dedicated slots and core TOAST.
[Phase 2a](phase_2a_query_en.md) now adds an experimental read-only
MATCH/WHERE/RETURN parser, resolved IR and SQL-backed execution.
[Phase 2b](phase_2b_paths_en.md) adds bounded quantified endpoint matching,
explicit WALK/TRAIL/ACYCLIC modes and an independent prefix-state ceiling.
[Phase 2c](phase_2c_path_metadata_en.md) adds named paths, lengths, ordered ID arrays,
and typed read projections of paths and their ordered members.
[Phase 2d](phase_2d_shortest_en.md) adds bounded unweighted ALL/ANY SHORTEST
per endpoint pair using enumeration and spillable sorting, not dedicated graph search.
[Phase 2e](phase_2e_mutations_en.md) adds fixed-pattern SET/REMOVE/DELETE through
VOLATILE `gql.execute`, with invoker RLS, independent affected/output bounds and atomic errors.
[Phase 2f](phase_2f_insert_en.md) adds single-node and ID-anchored edge INSERT
through the same API and the native reservation, endpoint lock and RLS mechanisms.
[Phase 2g](phase_2g_property_types_en.md) adds explicit scalar property casts and
numeric node predicates; the underlying properties remain JSONB.
[Phase 2h](phase_2h_node_labels_en.md) adds bounded node labels stored in
`native-v2` records, matching and fixed-pattern projections. Compact label IDs
and graph type declarations remain design targets.
[Phase 2i](phase_2i_property_constraints_en.md) adds label-scoped type and
required-property rules through native PostgreSQL CHECKs. It does not add
graph-schema DDL, a separate catalog, or a typed record layout.
[Phase 2j](phase_2j_fixed_paths_en.md) adds fixed read paths with per-hop
bindings, mixed directions and invoker SQL joins. Non-selective `gql.request`
paths can exceed 128 written terms; direct SQL paths retain the 64-term limit.
[Phase 2k](phase_2k_connected_patterns_en.md) combines fixed patterns with
shared entity variables and per-path metadata. Non-selective public requests
can exceed the direct SQL totals of 128 patterns and 128 written edge terms.
[Phase 2l](phase_2l_either_direction_en.md) lets fixed read patterns match stored
directed edges in either orientation, without changing storage.
[Phase 2m](phase_2m_boolean_where_en.md) adds Boolean predicates with SQL
null semantics while preserving shortest selection and edge INSERT anchors.
[Phase 2n](phase_2n_chunk_expand_en.md) adds an opt-in Expand strategy for
eligible quantified reads using the existing MVCC adjacency store with
authoritative row rechecks. [Phase 2s](phase_2b_paths_en.md) lets bounded
quantified paths traverse stored edges in either orientation at each hop.
Full GQL, graph-specific CBO, and Custom Scan below remain targets.

## 2. Goals and Design Principles

1. **Native graph data model:** Treat nodes, edges, paths, labels, and typed properties as first-class values backed by dedicated types and catalogs.
2. **Efficient multi-hop traversal:** Make adjacency enumeration a primitive, avoiding unnecessary chains of relational joins.
3. **High-concurrency, high-frequency I/O:** Support concurrent traversal and edge inserts/deletes, including hot, high-degree vertices.
4. **PostgreSQL transaction semantics:** Make SQL and GQL writes participate in the same transactions, snapshots, WAL, and recovery process.
5. **ISO GQL compatibility first:** Where language behavior conflicts, follow ISO/IEC 39075:2024 and applicable corrigenda before existing behavior or performance targets. Derive the [Lean reference model](../formal/README.md) directly from ISO to prove design properties and verify engine behavior. Prioritize §24.2 minimum conformance. Lean modeling and proofs are long-term work, not Phase 2 exit criteria. Document implementation-defined choices and extensions. Share graph operations, statistics, and optimization with outer PostgreSQL SQL where appropriate.
6. **Operational compatibility:** Preserve PostgreSQL backup, PITR, replication, monitoring, and VACUUM expectations.
7. **Incremental adoption:** Minimize PostgreSQL core changes and identify any upstream work explicitly.
8. **Good performance by default:** Let the engine choose execution strategies based on query shape, statistics, and measurements, without requiring opt-in tuning. Keep the ordinary plan when the benefit is uncertain, and validate the write and storage costs before making workload-specific indexes a default.

### Initial Non-goals

- Implementing every ISO GQL feature and semantic rule in the first release.
- Distributed graph storage, sharding, or multi-primary replication.
- Treating graph projections of existing relational tables as the only authoritative storage.
- Requiring a separate graph database process or an external proprietary storage system.

## 3. High-Level Architecture

```mermaid
flowchart TD
    GQL[ISO GQL API / parser] --> IR[Graph Relational IR]
    SQL[Outer SQL integration] --> IR
    IR --> OPT[Graph-aware cost-based optimizer]
    OPT --> EXE[PostgreSQL executor + graph operators]
    EXE --> NODE[Node Table AM]
    EXE --> EDGE[Edge Table AM]
    EXE --> ADJ[Versioned Adjacency Index]
    EXE --> PROP[Property Indexes]
    NODE --> CORE[PostgreSQL MVCC / WAL / locks / buffer manager]
    EDGE --> CORE
    ADJ --> CORE
    PROP --> CORE
```

**Major components**

| Layer | Responsibility |
| --- | --- |
| Language | ISO GQL parsing, semantic analysis, and type checking |
| Shared IR | Represent node/edge patterns, variable-length paths, filters, aggregates, and updates |
| Optimization | Choose anchors, traversal direction, join order, expand operators, and cardinality/cost estimates |
| Execution | NodeScan, EdgeScan, Expand, ExpandInto, VariableExpand, PathSearch, GraphJoin, GraphToRelation, GraphUpdate |
| Storage | Node/edge Table AMs, adjacency indexing, property indexing, and compaction |
| Foundation | PostgreSQL snapshots, transactions, WAL, recovery, and buffer management |

## 4. Logical Model and Type System

### 4.1 Data Types

- **`graphid`:** Logical identifier independent of physical tuple/page positions. Phase 1a uses a positive signed 64-bit scalar; installed storage adds graph-scoped uniqueness, allocation, and identity immutability. Consider 128-bit identifiers if globally scoped graph identity is required.
- **`graphlabel` / `graphlabels`:** Edge labels and node label sets backed by catalog-managed numeric IDs and compact representations.
- **`graphnode` / `graphedge` / `graphpath`:** Query-visible value types referencing stable identifiers, with lazy access to properties.
- **Properties:** Store frequently filtered properties in typed columns or typed property areas; retain JSONB or other variable-length storage for sparse, dynamic properties.

The analyzer and executor must consistently handle missing properties, NULL, GQL type semantics, parallel edges, self-loops, and path semantics.

### 4.2 Graph Schema and Catalogs

Dedicated catalogs define graphs, node types, edge types, endpoint constraints, labels, and property types. Catalog updates participate in PostgreSQL transactions and dependency management.

### 4.3 Conceptual SQL (Proposed API)

> **Note:** The following is proposed extension syntax and is not executable on an unmodified PostgreSQL installation.

```sql
CREATE EXTENSION pg_gql;

CREATE TABLE graph_nodes (
    id          graphid PRIMARY KEY,
    labels      graphlabels NOT NULL,
    properties  jsonb
) USING graph_node_am;

CREATE TABLE graph_edges (
    id          graphid PRIMARY KEY,
    source      graphid NOT NULL,
    target      graphid NOT NULL,
    label       graphlabel NOT NULL,
    properties  jsonb
) USING graph_edge_am;
```

## 5. Native Graph Storage

### 5.1 Node and Edge Table AMs

Separate Table AMs store nodes and edges according to their distinct physical access patterns.

- Node record: Graph ID, labels, property references, and the visibility metadata needed for MVCC.
- Edge record: Edge ID, source/target IDs, edge label, property references, and the visibility metadata needed for MVCC.
- Store edge identity once and reference the same Edge ID from outgoing and incoming adjacency indexes.
- Provide logical Graph ID → currently visible tuple/TID resolution. Do not confuse Graph IDs with PostgreSQL TIDs.
- Satisfy PostgreSQL's Table AM contract, conventional Index AM interaction, large property/TOAST handling, and VACUUM/ANALYZE requirements.

**Important:** A Table AM does not automatically confer correct MVCC or VACUUM behavior. The extension must implement visibility, mutation, and cleanup correctly within PostgreSQL's supported APIs.

The accepted implementation direction is a compact native row store combined
with conventional B-tree identity/property indexes and bounded compressed
adjacency. Reuse existing Index AMs before considering a dedicated index AM.
Keep large attributes out of hot topology records where useful, without losing
snapshot-consistent property access. Retain directional B-trees until their
replacement supports ordinary SQL, endpoint integrity, RLS and SSI equivalently.
The physical-codec boundary includes tuple slots/deformation, TOAST, index
building, row updates/locks and tuple rewrites, not just insertion and scanning.
The `native-v1` baseline implements this boundary with standard PostgreSQL
pages/MVCC headers and native bodies. It is not a custom page header,
transaction manager or measured performance advantage.

### 5.2 Property Representation

Use typed storage for common filtering predicates and allow conventional B-tree, GIN, or other relevant indexes on searchable properties. Carry Graph IDs and Edge IDs through traversal operators and materialize attributes only when required. Decouple topology from attribute updates so property-only changes do not rewrite adjacency arrays.

## 6. Mutable Adjacency Storage for Write-Intensive Workloads

### 6.1 Versioned Adjacency Store

Conceptually index by `(graph_id, node_id, edge_label_id, direction)` and use two complementary layers:

- **Base Adjacency:** Read-optimized sorted chunks, compressed neighbor arrays, and CSR where useful.
- **Mutable Delta:** Append-oriented, versioned edge insertion, deletion, and update records.

At read time, merge Base and Delta using the PostgreSQL snapshot and return only visible edges. Compaction safely drops obsolete versions and publishes refreshed base segments.

```text
Adjacency key: (graph_id, node_id, label_id, direction)
  Base:  [ (neighbor_id, edge_id), ... ]
  Delta: [ INSERT(edge_id, xmin), DELETE(edge_id, xmax), ... ]
  Read:  snapshot-aware merge(Base, Delta)
```

### 6.2 High-Degree Nodes and Concurrent Writes

- Very low degree: small contiguous arrays.
- Medium degree: sorted chunks.
- High degree: partitioned chunks with a directory.
- High update rate: distributed delta regions and fine-grained conflict control.
- Mostly static topology: highly compressed base data.

Avoid a single exclusive lock for an entire high-degree node. Spread writes across chunks with granular contention management. Compaction must preserve versions still needed by long-lived snapshots.

### 6.3 Storage Invariants

- Node/edge existence and adjacency-index visibility agree within a snapshot.
- Edge deletion is reflected in both incoming and outgoing indexes.
- Endpoint references and node-deletion/cascade policies are explicit.
- Self-loops and parallel edges remain distinguishable.
- Rebuilds, compaction, and crash recovery cannot cause lost or duplicated updates.

## 7. Transactions, MVCC, WAL, and Recovery

### 7.1 Shared PostgreSQL Transactions

Graph and SQL changes share `BEGIN`, `COMMIT`, `ROLLBACK`, savepoints, subtransactions, and snapshot rules. Uncommitted, rolled-back, and logically deleted graph records must remain appropriately invisible.

### 7.2 Isolation and SSI

- READ COMMITTED / REPEATABLE READ: Reads follow PostgreSQL snapshot semantics.
- SERIALIZABLE: Integrate adjacency-range predicate locking with SSI so phantom edge insertions that would change previous traversal results can be detected.
- Correctly coordinate node deletion with concurrent edge creation, endpoint integrity constraints, and concurrent DDL.

**Principle:** Do not create a parallel graph-specific commit order or independent isolation model.

### 7.3 Authorization and tenant isolation

Node- and edge-level RLS is required for tenants sharing one graph.
All graph reads and entity mutations must honor the invoker's ACLs and PostgreSQL
USING/WITH CHECK policies; traversal must not pass through invisible intermediate
nodes. Owners and BYPASSRLS roles retain PostgreSQL's documented exceptions.
RLS adds policy/endpoint work and can constrain optimization; benchmark its
performance tradeoff explicitly. Never silently bypass it for speed.
`native-v1` uses authoritative indexed SQL for active RLS and keeps mixed-tenant
compressed topology private. Future native operators need equivalent policy
enforcement before replacing this path.

### 7.4 WAL and Operational Durability

- Initial implementation: Prototype with existing PostgreSQL mechanisms such as Generic WAL where suitable.
- Later optimization: Consider a Custom WAL Resource Manager where warranted.
- Make page updates, adjacency publication, and compaction crash-safe and idempotent.
- Validate `pg_basebackup`, PITR, physical replication, and index consistency after restart/recovery.
- Design logical replication separately, with explicit decoding and apply semantics; it is not implied by physical replication support.

**Caveat:** Generic WAL, Custom WAL, and Table AM APIs are integration building blocks, not automatic correctness guarantees. Checkpoint behavior, buffer management, VACUUM, and recovery semantics remain acceptance requirements.

## 8. ISO GQL Frontend and SQL Integration

### 8.1 Shared IR

The ISO GQL frontend compiles into a Graph Relational IR. For example:

```text
GraphMatch
  NodePattern(label=Person, id=$1)
  EdgePattern(label=FOLLOWS, direction=OUT)
  Quantifier(min=1, max=3)
  NodePattern(label=Person, city='Tokyo')
  Project(node_id)
```

The IR must preserve language-specific meaning for path modes, quantifiers, NULL/missing semantics, filters, label tests, shortest-path constraints, and mutation rules.

### 8.2 Parser and Integration Boundaries

- **Initial:** Implement a standalone GQL parser and expose query execution through a SQL function/extension API such as `gql.query(...)`.
- **Intermediate:** Use Custom Scan and PostgreSQL planner hooks to integrate graph work with SQL where feasible.
- **Long term:** Expand parallel Custom Scan execution, RLS-aware native operators, and outer SQL planner integration across PostgreSQL major versions.

The initial function boundary is now implemented for the explicitly bounded
[Phase 2a subset](phase_2a_query_en.md), with invoker RLS, named JSONB parameters,
typed SQL result columns and materialized, resource-bounded execution.
It lowers analyzed IR to ordinary indexed SQL joins, not yet Custom Scan or a
graph-specific optimizer, and does not claim ISO GQL conformance.

Do not assume that arbitrary GQL grammar can be added directly to PostgreSQL's SQL parser using existing general-purpose extension APIs.

### 8.3 Conceptual GQL Query

```sql
MATCH (p:Person WHERE p.id = $1)
      -[:FOLLOWS]->{1,3}(q:Person)
WHERE q.city = 'Tokyo'
RETURN DISTINCT q.id
```

This expresses target functionality. Exact syntax and ISO GQL conformance must be established with feature-level tests.

## 9. Graph-Aware Optimizer and Execution Operators

### 9.1 Optimization Decisions

- Anchor selection and traversal direction (forward/reverse).
- `Expand` versus relational `JOIN`, and ordering of graph-pattern joins.
- Variable-length path planning, shortest paths, and path restrictions.
- Property predicate pushdown and late materialization.
- Adaptive execution when actual fanout greatly exceeds estimates.

### 9.2 Operators

| Operator | Purpose |
| --- | --- |
| `NodeScan` / `EdgeScan` | Find entities using labels/properties |
| `Expand` | Traverse one hop |
| `ExpandInto` | Verify connectivity between known endpoints |
| `VariableExpand` | Evaluate multi-hop and quantified patterns |
| `PathSearch` | Execute shortest-path and related algorithms |
| `GraphJoin` | Join graph patterns |
| `GraphToRelation` | Produce SQL-compatible tuples |
| `GraphUpdate` | Transactionally modify nodes and edges |

### 9.3 Graph Statistics

Maintain counts per node/edge label, in/out-degree distributions, conditional degrees by label combination, correlations between properties and degree, and samples of two-/three-hop neighborhoods. Mean degree alone is insufficient for graphs with skewed or high-degree nodes; explicitly model the tail and conditional fanout.

Relevant research includes Chimera (unified traversal-join planning), LiveGraph, and GTX (transactional graph storage). Their ideas require adaptation and validation against PostgreSQL MVCC and WAL behavior before adoption.

## 10. Implementation Strategy and Roadmap

| Phase | Deliverables | Exit criteria |
| --- | --- | --- |
| **0. Development Foundation** | PostgreSQL 18 baseline, PGXS packaging, Apple Container build/test environment | Extension installation and C library loading pass regression tests; not evidence of graph correctness |
| **1. Transactional Storage** | Graph IDs, dedicated node/edge Table AM formats, versioned chunks/delta and compaction, WAL, basic SQL APIs and node/edge RLS | One-to-three-hop traversal, concurrent INSERT/DELETE, RLS, compaction and recovery pass acceptance tests; native-v1 supplies the scoped physical AM baseline |
| **2. GQL Engine** | Parser, analyzer, IR, graph operators, foundational cost-based optimizer | Fixed/variable-length paths, typed properties, core mutations, and feature-level GQL conformance tests (§24.2 minimum conformance and all Annex D optional features) |
| **3. Advanced Integration** | Outer SQL–GQL integration optimization, parallel traversal, large-scale operations, performance verification | Mixed SQL–graph query optimization, parallel traversal, replication/PITR, and verified traversal performance equal to or better than Neo4j and Apache AGE on equivalent graph data |
| **4. Formal Verification, Hardening & Multi-Version Release** | Lean 4 equivalence proofs (pattern matching, path modes, type rules, optimizer rewrites), RLS-aware native operators and parallel CustomScan, PostgreSQL 19 compatibility, CI/CD & security/release workflows, and official release documentation | Zero-`sorry` Lean 4 proofs and engine equivalence checks, native RLS BFS and parallel CustomScan verification, PostgreSQL 18 & 19 full regression/isolation/TAP pass, and automated CI/security/release gating |

Phase 2 includes mixed fixed and quantified segments, multiple quantifiers,
GQL graph-type DDL and general pattern writes. See the
[completion scope and standards crosswalk](phase_2_features_en.md#phase-2-completion-scope)
and the [foundational CBO proposal](phase_2_cbo_en.md).

Use **C as the principal implementation language** for the PostgreSQL internal interfaces; select appropriate languages for tools, tests, and parser generation as needed.

The first Phase 1 slice is the independently testable
[identifier foundation](phase_1a_graphid_en.md). It does not implement graph
mutations or resolve the custom-storage gates.

Phase 1b adds the [test-only heap oracle](phase_1b_reference_en.md) with
same-graph node endpoints, RESTRICT deletion, bounded walks, isolation
permutations, crash restart, and logical restore. Its single-table layout is
not a replacement for the proposed dedicated Table AMs.

The installed [native-v1 baseline](phase_1_storage_en.md) uses dedicated native
node/edge AMs, heap-compatible pages/MVCC, adapted PostgreSQL 18.7 transaction
paths, core TOAST and physical WAL, directional B-trees, bounded compressed
adjacency, delta and batch compaction. Its own acceptance cases include RLS,
SSI, old snapshots, concurrent publication, logical/physical restore, standby
and PITR, plus physical native-frame/TOAST checks and rewrite/index acceptance.
The baseline requires PostgreSQL 18.7, fixes native column layouts and rejects AM
conversion; at `wal_level = logical` native rows use the heap tuple layout so
logical decoding reads them. It does not claim GQL
conformance or measured hundred-million-node capacity.

Phase 1 must introduce isolation and recovery tests alongside the first storage
mutations. Backup, PITR, and physical replication support must be validated before
being claimed, not deferred merely because phase 3 adds operational integration.

## 11. Validation and Acceptance Criteria

### 11.1 Correctness

- Publish ISO GQL coverage at feature level. The
  [Phase 2 feature matrix](phase_2_features_en.md#iso-gql-feature-matrix) tracks
  clauses and IDs, implementation limits and test
  evidence; it does not assert ISO conformance.
- Test fixed/variable-length paths, directionality, path modes, self-loops, parallel edges, NULL, and missing properties.
- Test concurrent reads/writes, SAVEPOINT/ROLLBACK, long-lived snapshots, SERIALIZABLE, and DDL conflicts.
- Test crashes, WAL replay, PITR, backup/restore, and consistency on physical replicas.
- Verify that compaction preserves visible results and stable Graph IDs.

### 11.2 Performance

Use LDBC SNB Interactive and representative read-heavy, write-heavy, and mixed workloads.

- Throughput and p50/p95/p99 latency for 1–3 hop and variable-length traversal.
- Insert/delete/property-update throughput and contention rates.
- Hot, high-degree vertices; sparse and dense graphs.
- WAL volume, cache hit rate, memory footprint, compaction/VACUUM overhead.
- Backup duration, recovery time, and replica replay lag.

Capacity must be designed for hundreds of millions of nodes, subject to hardware
and storage resources. Node count alone is insufficient: record edge counts,
degree skew, property sizes, working set and read/write mix. Once implementation
permits meaningful comparisons, measure Neo4j and Apache AGE on documented
hardware, equivalent query semantics, durability and resource settings, then
choose numerical latency/throughput targets. Report RLS-enabled and disabled
results separately. Small development tests are not capacity evidence.

## 12. Key Risks and Mitigations

| Risk | Mitigation |
| --- | --- |
| Complex Table AM MVCC/TID/VACUUM contract | Build and validate transactional correctness and recoverability first; reuse PostgreSQL test infrastructure |
| Hot high-degree vertices | Partition adjacency chunks, fine-grained concurrency, adaptive compaction |
| Excessive delta growth | Snapshot-safe compaction and operational observability |
| GQL vs PostgreSQL type/NULL semantic differences | Typed IR, explicit semantic rules, conformance suite |
| Separation between SQL and graph optimization | Shared IR, Custom Scan, staged PostgreSQL core integration |
| WAL, backup, or replication inconsistency | CI crash tests and PITR tests from the first phase |
| Managed PostgreSQL extension restrictions | Check supported custom AMs and `shared_preload_libraries` policy per target service |

## 13. Proposed Architectural Decisions

| Decision area | Proposed direction |
| --- | --- |
| Packaging | PostgreSQL-internal native graph extension |
| Primary language | ISO GQL (ISO/IEC 39075:2024 + Cor. 1:2026) |
| Node and edge storage | Dedicated Table AMs |
| Identifiers | Stable Graph IDs independent of physical TIDs |
| Adjacency | Versioned CSR/sorted chunks plus mutable delta |
| Transactions | PostgreSQL MVCC, SSI, and WAL as the authority |
| Execution | Graph operators with PostgreSQL Custom Scan integration |
| Optimization | Graph statistics and unified traversal-join cost model |
| Implementation | Primarily C |
| Sequence | Transactional storage → GQL → SQL and advanced integration |

**End state:** Not a graph database deployed next to PostgreSQL, but **PostgreSQL itself providing both relational and native graph processing**.

## 14. References

- ISO/IEC 39075:2024, *Information technology — Database languages — GQL*.
- PostgreSQL Documentation, *Table Access Method Interface* and *Index Access Method Interface*.
- PostgreSQL Documentation, *Custom Scan Providers* and *Generic WAL Records*.
- LiveGraph, *A Transactional Graph Storage System with Purely Sequential Adjacency List Scans*.
- GTX, research on transactional graph storage (2024).
- Chimera, *A System Design of Dual Storage and Traversal-Join Unified Query Processing* (PVLDB 2024).

## 15. Implementation Gates from Design Review

The findings and required evidence are detailed in the
[bilingual design review](design_review_en.md). These are open design decisions,
not implementations or new claims of PostgreSQL compatibility.

| Gate | Decision required before the affected implementation |
| --- | --- |
| R1: Visibility | Authoritative edge version versus adjacency-owned MVCC; command/subtransaction visibility, freezing, and stable-ID resolution |
| R2: Compaction/WAL | Writer cutover, reader pinning, durable publication, cleanup horizons, multi-page updates, and crash tests |
| R3: SSI | Predicate locking and conflict checks for all traversal reads/writes, including empty ranges |
| R4: Identity/integrity | Graph membership, ID allocation/scope, endpoint locking, deletion policy, and lock order |
| R5: Authorization | Ownership, ACL/RLS behavior, invoker execution, and safe name/parameter resolution |
| R6: DDL/operations | Extension metadata/dependencies, logical dump/restore, DDL, format upgrades, and WAL deployment policy |
| R7: Type/API contract | Operators/operator classes, query parameters, typed SQL results, and planner boundary |
| R8: Query semantics/resources | Path/NULL/missing rules, cancellation, memory/spill policy, and explicit resource errors |
| R9: Acceptance | Incremental storage milestones, reference model, recovery coverage, and measured performance thresholds |

Implementation starts from PostgreSQL 18 and the
[Apple Container development workflow](development_en.md). Other PostgreSQL
majors, managed-service compatibility, and ISO GQL feature support require
separate validation. Project-owned code and documentation default to the MIT
License. PostgreSQL-derived implementation code retains the PostgreSQL License
and upstream notices; see [NOTICE](../NOTICE). Third-party dependencies require
their own license review.
