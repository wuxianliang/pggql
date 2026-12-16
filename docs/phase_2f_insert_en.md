# Phase 2f: Transactional Node and Edge INSERT

**Status:** An experimental extension to [`gql.execute`](phase_2e_mutations_en.md).
The sixth argument bounds batch INSERT, and a seventh can explicitly bound
states for a quantified input match. `gql.query` and native storage are unchanged.
This subset does not claim ISO GQL conformance.

## Syntax

Create one node with a standalone INSERT:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'INSERT (n {name: $name, active: TRUE})
     RETURN GRAPH_ID(n), n.name',
    '{"name":"Grace"}', 1, 1
) AS t(node_id gql.graphid, name jsonb);
```

Create one directed edge between two existing nodes in the selected graph:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a), (b) WHERE GRAPH_ID(a) = $"from" AND GRAPH_ID(b) = $to
     INSERT p = (a)-[e:KNOWS {rank: 1}]->(b)
     RETURN GRAPH_ID(e), LABEL(e), NODE_IDS(p), e.rank',
    '{"from":1,"to":2}', 1, 1
) AS t(edge_id gql.graphid, label text, node_ids gql.graphid[], rank jsonb);
```

Find an existing node by property, then create and connect a new node in the
same INSERT:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a WHERE a.name = $"existing"), (b) WHERE GRAPH_ID(b) = 2
     INSERT p = (a)-[:KNOWS]->(n:Person {name: $name})<-[:KNOWS]-(b),
            (n)-[:KNOWS]->(n)
     RETURN NODE_IDS(p), EDGE_IDS(p), n.name',
    '{"existing":"Ada","name":"Katherine"}', 1, 4
) AS t(nodes gql.graphid[], edges gql.graphid[], name jsonb);
```

Find a fixed path and create a new edge between its nodes:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH old = (a)-[e:KNOWS WHERE e.rank IS NULL]->(b)
     WHERE a.name = $"from" AND b.name = $to
     INSERT fresh = (b)-[:INTRODUCED_BY]->(a)
     RETURN EDGE_IDS(old), EDGE_IDS(fresh)',
    '{"from":"Ada","to":"Grace"}', 1, 1
) AS t(old_edges gql.graphid[], new_edges gql.graphid[]);
```

The [Phase 2a example](phase_2a_query_en.md) creates `query_example` with nodes
1 and 2. Copy the matched node's `name` to a new node without reusing it as an
endpoint:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a) WHERE GRAPH_ID(a) = 1
     INSERT (n:"Copy" {name: a.name})
     RETURN n.name',
    '{}', 1, 1
) AS t(name jsonb);
```

INSERT accepts up to four comma-separated paths with at most eight
directed edges in total. In each path, a node occurrence creates a node unless
its name already refers to a matched or previously declared node. A reused
node may not declare labels or properties. Each edge creates a new entity and
requires one label; a named edge must have a fresh variable. Use `:` or `IS`
to introduce labels on new nodes or edges. At least one
element must be created. `RETURN` and `RETURN DISTINCT` use the existing exact
SQL result types. With explicit or implicit `FINISH`, `gql.execute` exposes the same single
`bigint` result as `RETURN COUNT(*)`: it counts result bindings, not created
elements. Declare the SQL result with `AS t(count bigint)`.
Each optional path name exposes metadata in
pattern traversal order, regardless of how its edges are stored. RETURN uses
the inserted images, including changes by BEFORE triggers.

MATCH can use up to four fixed patterns with at most eight edge terms,
independently of the INSERT limits. Fixed paths support either direction,
named paths, and the same label and
[WHERE predicates](phase_2m_boolean_where_en.md) as fixed reads. RETURN
can include scalar values from matched or inserted elements, including
[`ELEMENT_ID(variable)`](phase_2a_query_en.md#element-identifiers), and path
metadata. INSERT can reuse matched node variables within the INSERT pattern
limits. A MATCH pattern, including an anonymous standalone node, may just
provide a condition for writing. Matched edges cannot be
reused as INSERT edges, and new variables are not in scope in MATCH.

After row security and filtering, zero binding rows mean no write. With the
original API, one row supplies the INSERT, and a second row raises `21000`
before any ID is reserved, even if only an anonymous edge differs.

An edge-only INSERT between existing nodes keeps the original single SQL
statement when MATCH consists only of standalone nodes with required
top-level `GRAPH_ID` equalities and no inline `WHERE`, and inserted
property values do not reference MATCH bindings. Reading a MATCH binding
in an INSERT property expression always uses staged execution. ID comparisons use
the existing exact positive-integer conversion rules; a null equality
matches nothing. Separate MATCH names may resolve to the same ID, and a
single node can be reused on both sides for a self-loop.
Incoming syntax `(b)<-[e:KNOWS]-(a)` stores the edge from `a` to `b`, with
path metadata ordered from `b` to `a`. Parallel edges get new IDs.

Every new element allows an optional `{key: value, ...}` property list with
distinct keys and at most 32 entries across the statement. Omission or `{}`
creates an empty property object.
Values support the same [scalar expressions and limits as SET](phase_2e_mutations_en.md#properties-and-returned-images),
including searched `CASE`, arithmetic, comparisons, and strict casts.
References can use a named singleton MATCH node or edge or the length and
ordered ID lists of a named MATCH path. For example,
`{amount: e.unit_price * $quantity, from_id: ELEMENT_ID(a)}` combines
captured values with a parameter and stores the captured identifier of `a`
as a JSON string. Expressions use the saved MATCH values during the write
stage. Evaluation errors roll back every insertion in the statement, although sequence gaps
can remain. Parameters and uncast copies can contain objects or arrays. A missing source property
or a whole-value NULL/JSON null omits the destination key; nested nulls
remain. Property keys, labels, literals and input parameters are bound, not
interpolated into SQL. Group mappings and horizontal aggregates follow
the same rules as in SET. Property objects using them are evaluated only
for selected bindings under the pinned MATCH snapshot and passed to
the write stages. INSERT-created variables, complete
path values and graph element values cannot supply property values directly.
[Phase 2h](phase_2h_node_labels_en.md) adds node labels and endpoint label matching.
The pattern after `INSERT` itself cannot be quantified.

## Bounded batch INSERT

Pass `max_bindings` as the sixth argument to apply a pattern to more than
one MATCH row. This overload accepts only INSERT. For example, each of two
nodes can receive its own new neighbor and edge:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (a) WHERE GRAPH_ID(a) = 1 OR GRAPH_ID(a) = 2
     INSERT (a)-[e:TAGGED]->(:Batch)
     RETURN GRAPH_ID(e)',
    '{}', 2, 4, 2
) AS t(edge_id gql.graphid);
```

`max_bindings` is 1–256. A value of 1 keeps the original `21000` behavior;
exceeding a higher bound raises `54000`, without partial writes or ID
allocation. MATCH runs once before writes and stops at the first qualifying
binding over the limit; this does not bound scan or join work.
Each visible binding gets its own INSERT pattern, including rows that
differ only in an anonymous element. New writes do not feed back into
MATCH, and binding and result order are unspecified.

An [input page](phase_2e_mutations_en.md#pagination) after `MATCH` and any
`WHERE` applies before `max_bindings`, including for ID-anchored inputs and
quantified matches. Equivalent quantified splits collapse before
paging. `LIMIT 0` supplies no bindings; it does not skip quantified state checks.

The mutation bound counts the total new nodes and edges across all
bindings in the input page and is checked before any ID allocation. Each
successful binding contributes one RETURN input row, not one row per inserted
entity. [Grouping and vertical aggregation](phase_2e_mutations_en.md#grouping-mutation-results)
use the captured inserted images and matched values, including in the staged
form. `DISTINCT` and a terminal page follow grouping and apply before `max_rows`
without reducing writes or affecting the binding bound. For staged INSERT
without grouping or `DISTINCT`, the post-page row count can be checked before
writing. A result error rolls back all writes, but sequence gaps can remain.

## Quantified MATCH input

MATCH can combine up to four [fixed or quantified paths](phase_2b_paths_en.md#composing-quantified-paths),
with at most eight written edge terms in total. Each path has a 64-hop bound
on finite terms. [Unbounded input](phase_2b_paths_en.md#unbounded-quantifiers-g061)
requires a reuse restriction or an eligible finite-selector `WALK`. Direction,
zero hops and inline predicates work as for reads. Matched singleton nodes,
including intermediate boundaries, can be reused. Singleton nodes and fixed
edges can supply property values. RETURN can include matched path metadata,
ordered groups and horizontal aggregates, including ragged groups. Creation
properties can use mapped group arrays and horizontal aggregates, but cannot
use a group as a single graph element.

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH ALL SHORTEST TRAIL p = (a)-[:KNOWS]->(m)-[more:KNOWS]->{0,2}(b)
     WHERE GRAPH_ID(a) = $"from"
     INSERT (a)-[e:REACHED {name: CAST(b.name AS STRING)}]->(b)
     RETURN GRAPH_ID(e), EDGE_IDS(p), more',
    '{"from":1}', 16, 16, 16, p_max_states => 1000
) AS t(edge_id gql.graphid, matched_edges gql.graphid[], extra_hops gql.graphid[]);
```

Distinct paths count separately, even between the same endpoints. Splits of
the same path with identical named bindings collapse before `max_bindings`
is checked. A different named boundary or group is a separate binding, even
when not projected. The five-argument form still permits at most one
binding. For quantified INSERT the five- and six-argument forms default to
100,000 states. The seven-argument form accepts `p_max_states` from 1 through
1,000,000.

The state count includes visible seeds after start filtering and admitted
hops. Segmented paths also charge boundary advances and repetition entries,
including transitions that consume no hop. The count includes states later
filtered or reduced as duplicates. Exceeding `max_states` raises `54000`
before ID allocation, including when no path qualifies. The limit does not
bound individual scans, I/O, memory or time.

## Path selection for INSERT

`ANY [k]` and all [read-side shortest selectors](phase_2d_shortest_en.md)
are available on fixed and supported quantified MATCH inputs.
They select matches independently per ordered endpoint pair before joining.
The [scope rules for selective paths](phase_2m_boolean_where_en.md#non-local-inline-predicates-g041)
apply to write inputs too. Pattern predicates and caller RLS apply before selection;
clause `WHERE` applies after it. Rejected paths are not replaced. Only surviving
selected bindings count toward `max_bindings`.

The write path stages bindings before making changes. Fixed inputs use the
same SQL joins and ranking as reads; `max_states` does not apply. Quantified
inputs use the authoritative SQL enumerator, not read-side BFS. With a
selective prefix, the write consumes the enumeration within the state limit
and sorts candidates, spilling to disk as needed under PostgreSQL `work_mem`.
Composed inputs share one state budget across all paths. Without selection,
single-path inputs stream states and keep only distinct qualifying bindings.

## Visibility, privileges and atomicity

Each native INSERT uses `RETURNING` and reserves its ID through `_ids` and the
existing sequence. On the staged path, the engine checks the input and
mutation bounds, locks all distinct existing endpoints in ID order, then
inserts new nodes before their edges within each binding. The stages share
one MVCC snapshot and advance the SQL command ID so later stages, such as
edge RLS policies, can see earlier writes within the same call.
As with native SQL writes, callers need graph USAGE/SELECT, reservation
INSERT/SELECT and sequence USAGE, and INSERT on the target table. Edge INSERT
also uses the native `FOR KEY SHARE` endpoint checks in ascending ID order,
including the required node UPDATE privilege (for example `UPDATE(id)`) and
any applicable policies. No privileged write or private adjacency is used.

A missing or RLS-hidden node or edge cannot supply a match. MATCH predicates,
RETURN values for matched elements, and copied properties use the original
snapshot. Copying uses the source value captured in each binding; it does not
reread the source during INSERT. `RETURN n` or `RETURN e` can project a
[typed singleton value](phase_2a_query_en.md#singleton-element-values).
Matched rows use their MATCH images; new rows use native `RETURNING` images,
including BEFORE-trigger rewrites. On the single-statement path, if a trigger
redirects an edge, `NODE_IDS` for the INSERT path follows the stored edge in
traversal order, while matched variables retain their original bindings.
The resulting row is subject to the same constraints, triggers and policies
as any other INSERT. The native endpoint trigger rechecks and locks the
nodes used as new edge endpoints;
other matched elements are not locked or rechecked when writing. If a matched
endpoint is concurrently deleted before the lock, the operation fails
(`23503` under READ COMMITTED or potentially `40001` at stronger isolation).
Native foreign keys and adjacency maintenance continue to run.

`RETURN p`, `ELEMENTS(p)`, `NODES(p)`, and `EDGES(p)` can project typed values
from fixed and supported quantified `MATCH` paths and named subpaths.
`GROUP_ELEMENTS(g)`, `GROUP_PATHS(leg)`, and [group property projections](phase_2b_paths_en.md#group-variables)
return ordered arrays.
After selection and input paging, the result SQL reads the ordered members
with invoker ACLs and RLS under the original MATCH snapshot and command ID.
Later inserts and trigger changes do not replace these member images. A
missing member during projection fails with `42501` rather than returning a
shorter list. Horizontal aggregates also read the pinned MATCH snapshot.
Grouping and vertical `COUNT` can use list identity without a typed
projection.

`p`, `ELEMENTS(p)`, `NODES(p)`, and `EDGES(p)` also support named creation
paths, including a single node or a self-loop. They keep traversal order and stored edge
direction. Staged INSERT uses captured MATCH rows for reused nodes and native
`RETURNING` rows for new elements. It does not reread new elements after
AFTER triggers. A single-statement edge INSERT uses the actual `RETURNING`
edge, even if a trigger redirects it, and reads those endpoints under
the statement snapshot and invoker ACLs and RLS. If either endpoint is
unavailable to that snapshot, a projection that includes the nodes fails with `42501`.

The inserted row must pass INSERT WITH CHECK **and** be visible under SELECT
RLS, even when RETURN contains only a constant such as `PATH_LENGTH(p)`.
Either policy failure is an error, not a successful write with empty output.
On the original single-statement path, a BEFORE trigger can suppress insertion;
the row is not counted or returned, but its ID reservation can remain. A
staged INSERT fails as a whole (`27000`) if a trigger suppresses an
element or rewrites an edge endpoint. Sequence gaps after failed or rolled-back
inserts are normal.

The existing VOLATILE snapshots, read-only restrictions, `max_rows` and
`max_mutations` apply. Only newly inserted graph entities count, not matched
elements, reservations or trigger work. Statement errors and savepoint
rollback remove inserted entities and their reservations. Committed IDs
are not reused after deletion. MVCC, WAL and `wal_level = logical`
behavior remain those of native storage.

`query_insert`, `query_pattern_insert`, `query_insert_rls` and
`storage_query_insert` cover binding cardinality, exact limits, path
bindings, property copies, rollback, invoker ACL/RLS, concurrent endpoint
deletion, quantified state limits and split reduction, and snapshot stability.
