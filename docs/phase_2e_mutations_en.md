# Phase 2e: Transactional MATCH SET/REMOVE/DELETE

**Status:** An experimental mutation subset, not completion of Phase 2 or an
ISO GQL conformance claim. Native storage and the read-only `gql.query` contract
remain unchanged. A separate VOLATILE entry point executes writes.
[Phase 2f](phase_2f_insert_en.md) extends the same API with scoped INSERT.

## API and supported statements

```sql
gql.execute(
    p_graph text,
    p_query text,
    p_parameters jsonb DEFAULT '{}',
    p_max_rows integer DEFAULT 100000,
    p_max_mutations integer DEFAULT 100000
) RETURNS SETOF record
```

The function is SECURITY INVOKER and PARALLEL UNSAFE, with the same fixed
search path as `gql.query`. Exact SQL result-column definitions are mandatory.
Both bounds accept 1..1000000; null arguments use `22004`, invalid bounds `22023`.
Graph-name/query/parameter limits are 127 characters/2 MiB/1 MiB, with
64 RETURN expressions and 32 WHERE comparisons. The existing expression,
parameter and exact result-type rules apply.

One mutation clause must follow MATCH and optional WHERE, before an optional
RETURN or RETURN DISTINCT:

```text
MATCH (n) WHERE GRAPH_ID(n) = $id
SET n.name = $name, n.active = TRUE RETURN GRAPH_ID(n), n.name

MATCH (n) WHERE n.active = FALSE REMOVE n.note RETURN GRAPH_ID(n)

MATCH p = (a)-[e:LINK]->(b) WHERE GRAPH_ID(a) = $id
SET e.rank = 3 RETURN GRAPH_ID(e), e.rank, NODE_IDS(p)

MATCH (b)<-[e:LINK]-(a) WHERE GRAPH_ID(e) = $id DELETE e RETURN GRAPH_ID(e)

MATCH (n) WHERE GRAPH_ID(n) = $id DELETE n RETURN GRAPH_ID(n), n.name

MATCH (a)-[:KNOWS]-(b), (b)-[:KNOWS]->(c) WHERE GRAPH_ID(c) = $id
SET a.connected = TRUE RETURN GRAPH_ID(a), a.connected

MATCH (a)-[e:KNOWS]->(b) WHERE GRAPH_ID(a) = $id
SET e.source_name = CAST(a.name AS STRING), e.previous_rank = e.rank RETURN GRAPH_ID(e), e.source_name
```

Fixed MATCH supports named node or edge targets in up to four patterns
with at most eight edge terms. Both directed and either-direction matches
are supported, with labels and [inline predicates](phase_2m_boolean_where_en.md).
An entity is affected at most once. A direct single-target write produces
one result input per affected target; batched writes use the selected bindings
as their result inputs. With explicit `FINISH` or no result clause, the GQL
write produces no result rows. The SQL API `gql.execute` exposes the same
single `bigint` as `RETURN COUNT(*)`, including zero when there are no result
inputs. Declare the SQL result with `AS t(count bigint)`.

`SET n:Active&Reviewed` adds node labels that are not already present;
`REMOVE n IS Active` removes a label if present. Both accept `:` or `IS`.
On a pggql edge, `SET e:REVIEWED` or `SET e IS REVIEWED` replaces its
single label without changing its ID or endpoints. An edge cannot have
multiple labels, and `REMOVE` cannot remove its only label. Label and
property updates can be combined for the same element. The resulting row
must satisfy SQL privileges, RLS and graph type constraints, including
endpoint foreign keys.
`SET n = {name: n.previous_name, active: TRUE}` replaces every property on the
target. Unlisted and null-valued properties are absent from the new map;
`SET n = {}` clears it. All right-hand sides use the old values. A replacement
can accompany label updates and edits to other variables, but not
individual property assignments to the same variable.
`SET n = $properties` (or `SET e = $properties` for an edge) also replaces the
entire map. Pass a named JSON object, for example
`'{"properties":{"name":"Ada","active":true}}'` as `p_parameters`.
The object counts as one SET item and is subject to the parameter payload
limit. Top-level null values are omitted; nested JSON nulls are retained.
An empty object clears the map. A missing parameter key raises `42000`.
JSON null and other non-object values raise `22023`, even when no rows
match; an SQL NULL parameter map raises `22004`. This form supports the
same fixed and quantified matches,
write privileges, RLS, and graph type checks as a property list.
`DELETE` and `NODETACH DELETE` reject a node deletion that would leave an
incident edge. `DETACH DELETE n` deletes the selected nodes and their
incoming and outgoing edges in one statement. A self-loop or an edge joining
two deleted nodes is deleted once. `RETURN` uses old images for deleted elements. `DETACH DELETE e` on an edge
is ordinary edge deletion.

Node detaching requires `DELETE` on both tables and the `SELECT` privileges
used for matching and finding incident edges. RLS applies to both deletes.
The edge deletion uses PostgreSQL's current write snapshot after locking and
deleting the target nodes, and finishes before their foreign-key checks.
At `READ COMMITTED` it can remove an edge committed while the node deletion
waited. If RLS or the transaction snapshot prevents removal, PostgreSQL
rejects the whole detach rather than leaving an orphaned edge.

A single-node match and a single directed hop targeting its edge can return
named path metadata and other bound elements. Other direct single-target
writes can return only expressions on the target (`0A000` otherwise).

`SET`, `REMOVE`, `DELETE`, `NODETACH DELETE`, and `DETACH DELETE` can target
multiple singleton variables on fixed or quantified inputs. For example,
`SET a.x = b.x, b.x = a.x` reads both values before writing, and
`DETACH DELETE a, e` deletes explicit and incident edges under the same
`max_mutations` limit. Batched writes combine disjoint or identical assignments
to the same physical row, reject conflicting assignments with `21000`, and
apply each distinct target once. They return one result input per selected
binding. If a selected target changes concurrently or a policy or trigger
suppresses its write, the whole statement fails with `40001`.
`gql.query` rejects mutation clauses, and `gql.execute` rejects read-only
statements (`0A000`), rather than changing the read API's volatility/snapshot.

For example, after the [Phase 2a setup](phase_2a_query_en.md):

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH (n) WHERE GRAPH_ID(n) = $id
     SET n.name = $name RETURN GRAPH_ID(n), n.name',
    '{"id":1,"name":"Ada Lovelace"}', 1, 1
) AS q(node_id gql.graphid, name jsonb);
```

### Path selection for mutation inputs

Fixed and eligible quantified matches can use `ANY [k]` and
the shortest selectors, including `SHORTEST k` and `SHORTEST k GROUPS`. They use the
[read-side rules](phase_2d_shortest_en.md#pairwise-minimum-and-ties) per ordered
endpoint pair. Pattern conditions and invoker RLS apply before selection and
clause WHERE after it. A path rejected by WHERE is not replaced. Target IDs are
deduplicated after selection and qualification, not used as the selection key.
Fixed selection uses the mutation's SQL snapshot and does not charge traversal states.
In [multi-pattern fixed inputs](phase_2k_connected_patterns_en.md), selection
precedes the join. Selective paths follow the [read-side scope rules](phase_2m_boolean_where_en.md#non-local-inline-predicates-g041).
For fixed single-target writes with selection or pagination,
native DML rechecks the original qualified witness using the current target
row, without choosing a replacement.

Mixed predicates and optional terms that test mutable target values use a
batched write. This keeps the original qualification, including which terms
were skipped, and checks the matched target row versions instead of re-ranking
or applying the predicate to a different witness.

### Quantified MATCH

A quantified match may target a singleton node or fixed edge, including in
mixed segments and repeated subpaths. Group variables cannot be targets.
Batched writes accept reuse-restricted unbounded patterns and eligible
unrestricted `WALK` with finite selectors using the segmented enumerator.
They do not use the read-side BFS.
For example:

```sql
SELECT *
FROM gql.execute(
    'query_example',
    'MATCH ALL SHORTEST WALK (a)-[:KNOWS]->{1,2}(b)
     WHERE GRAPH_ID(a) = $"from" AND (b.seen IS NULL OR b.seen = FALSE)
     SET b.seen = TRUE RETURN GRAPH_ID(b), b.seen',
    '{"from":1}', 16, 16, p_max_bindings => 1, p_max_states => 1000
) AS t(node_id gql.graphid, seen jsonb);
```

The five-argument form defaults to 100,000 exploration states. For quantified
MATCH, the seven-argument form accepts `p_max_states` from 1 through 1,000,000.
Pass `p_max_bindings => 1` for SET, REMOVE or DELETE; this argument position
is shared with INSERT and does not limit the number of mutation targets.
A different binding value is rejected (`22023`). The six-argument form
remains INSERT-only, and fixed MATCH does not accept an explicit state
limit (`0A000`).

The executor enumerates authoritative, RLS-visible paths once before DML;
it does not use read-side BFS, Chunk Expand or neighbor sharing. Selective
prefixes sort candidates, which can spill under PostgreSQL `work_mem`.
The state ceiling counts visible seeds and admitted hops, plus boundary and
repetition advances for segmented paths. It counts states that produce no
match or another match for the same target. Exceeding it raises `54000` before
writing, independently of `max_mutations` and `max_rows`.

## Properties and returned images

SET/REMOVE accept at most 32 items across targets.
Repeated keys are rejected (`42701`); structural identities, endpoints and whole
entity assignment are not writable through this grammar.
For example, `n.id` or `e.label` is an ordinary JSONB property key, not
`GRAPH_ID(n)` or `LABEL(e)`.
SET accepts scalar literals, named JSONB parameters, `variable.property`,
element identifiers, `LABEL`, `LABELS`, labeled predicates, and named MATCH
path metadata (`PATH_LENGTH`, `NODE_IDS`, `EDGE_IDS`). These can
be combined with parentheses, unary `+` and `-`, decimal arithmetic
(`+`, `-`, `*`, `/`), string concatenation (`||`), equality, numeric ordering,
`IS [NOT] NULL`, Boolean `NOT`/`AND`/`OR`, strict
[`CAST(expression AS type)`](phase_2g_property_types_en.md), supported
[scalar `CASE` forms](phase_2a_query_en.md#scalar-expressions-on-matched-rows),
`COALESCE`, and `NULLIF`.
For example, `SET e.total = (e.unit_price + $fee) * e.quantity`.
Equality compares JSONB values without coercion. Numeric ordering does not
coerce strings to numbers. Boolean operators use three-valued logic. `CASE`
evaluates only the chosen result; an omitted `ELSE` yields null if no test is true.
`COALESCE` evaluates only up to the first non-null value. `NULLIF` uses the
same equality and can produce an ordinary null assignment.
Property expressions are limited to 256 terms per statement and 32 levels
of parentheses, casts, unary operators, aggregate calls or nested `CASE`.
`ELEMENT_ID` stores a JSON string and `GRAPH_ID` a JSON number; neither
changes the element's identity. These references can read
the target itself in any supported pattern. They can read a non-target
endpoint in a direct write only when targeting an edge in a single directed
hop. Otherwise, `SET` uses a batch to read other singleton bindings, even
with just one target variable. It writes each physical target once when
its selected witnesses agree and raises `21000` when they disagree on a
property. Quantified path metadata comes from each selected MATCH witness.
Lengths are JSON numbers, and ID lists are ordered arrays of JSON numbers.
Expressions over a MATCH group, or over group members bound one per
iteration of the same repeated body, store JSON arrays. For example,
`SET a.costs = e.weight * n.factor` stores each iteration's computed cost.
Arrays retain order, duplicates, missing values as JSON nulls, and ragged
nesting, including empty groups. A scalar reference to a singleton `MATCH`
binding uses the same pre-write value for every member. Independent groups
are not aligned. Complete path and graph element values cannot be assigned directly.
`COUNT`, `SUM`, `AVG`, `MIN` and `MAX` reduce MATCH groups with the same
typing, `DISTINCT` and leaf-wise rules as in `RETURN`. For example,
`SET a.total = SUM(e.weight * a.factor)` stores a single total for a flat
group, or one total per innermost list for a ragged group. The result can
be used with singleton values or in `CASE`. Vertical and nested aggregates
are not supported in property expressions.
Parameters and uncast copies can be objects or arrays. A cast validates
the source and writes a JSONB scalar; it does not declare a type for the
destination key. Evaluation errors abort the statement.
[Phase 2i](phase_2i_property_constraints_en.md) adds
opt-in stored-property constraints.

SET replaces the named keys while preserving all others. Each assignment
reads the image before this UPDATE, not the result of earlier assignments
in the same SET. For example, `SET n.x = n.y, n.y = n.x` swaps the values.
A missing source property or a whole-value NULL/JSON null removes the
destination key, as does REMOVE; nested JSON null is retained.
Removing an absent key is allowed. Use `SET n = {...}` or `SET n = $properties`
to replace the entire property object.
Data, keys and labels are bound parameters, not interpolated into SQL.

WHERE examines the old matched row. UPDATE RETURN uses the new target image,
including BEFORE-trigger rewrites; DELETE RETURN uses the deleted image.
This is PostgreSQL RETURNING behavior, not a re-read after AFTER-trigger
secondary changes. Where allowed, non-target endpoint values come from the
statement match, and path metadata keeps the usual types and traversal order.
`RETURN n` or `RETURN e` projects the eligible singleton row as
[`gql.node_value` or `gql.edge_value`](phase_2a_query_en.md#singleton-element-values),
including for targets selected from a supported quantified match. Edge values
contain endpoints in stored direction.

For a fixed single-node match or a fixed directed one-hop match targeting
its edge, `p`, `ELEMENTS(p)`, `NODES(p)`, and `EDGES(p)` also return
[typed paths or element lists](phase_2c_path_metadata_en.md),
including named subpaths. The path uses the target row immediately before
the write and the endpoint witnesses from the statement match. Under
READ COMMITTED, a concurrent update can change that old target row if it
passes PostgreSQL's native recheck; the path does not redo selection or paging.
For example, `MATCH p = (a)-[e]->(b) SET e.seen = TRUE RETURN e, p` returns
the updated edge separately from its pre-update image in the path.
Batched writes can also return path results. Quantified batches can return
group identities, `GROUP_ELEMENTS`, `GROUP_PATHS`, element-wise mappings,
and horizontal aggregates, including reductions over ragged groups.
These path and group results use the original match; singleton results use
the new images for updated elements.

`ELEMENT_ID` can also be used in MATCH predicates, input sort keys and
scalar `RETURN` expressions, including result grouping and vertical aggregate
inputs. The usual MATCH and mutation result binding limits apply.

### Grouping mutation results

`RETURN` supports [explicit grouping and vertical aggregates](phase_2a_query_en.md#grouping-and-aggregation),
for example `MATCH (n) SET n.seen = TRUE RETURN COUNT(*) GROUP BY ()`.
Grouping and `DISTINCT` operate on the returned rows, not on the input
matches. Eligible path expressions support grouping and vertical
`COUNT([DISTINCT] …)` by ordered path identity. `COUNT(*)` counts affected
rows, excluding trigger-suppressed rows. A global group still returns a
row on empty input. Grouping keys and
aggregate operands obey the same binding restrictions as scalar `RETURN`.
Horizontal aggregation is read-only. Row order is unspecified.

## Pagination

`ORDER BY`, `OFFSET`/`SKIP`, and `LIMIT` have two independent positions, with
the same [count syntax as reads](phase_2a_query_en.md#result-pagination):

- Before `SET`, `REMOVE`, or `DELETE`: page the matches after path selection
  and clause `WHERE`, but before deduplicating target IDs. Sort keys may use
  supported MATCH expressions, including bindings other than the target.
  Quantified matches still charge all exploration states, even for `LIMIT 0`.
- After `RETURN`: page the results after any grouping and `DISTINCT`. Sort keys
  must be projected expressions or their GQL `AS` aliases. The page limits
  `max_rows` usage but does not suppress writes, triggers, strict `RETURN`
  casts, or charging `max_mutations`. An input sort does not order the
  returned images; use a terminal `ORDER BY` to determine result page membership.

## Isolation, privileges and atomicity

The write is one ordinary UPDATE or DELETE with RETURNING. For fixed MATCH
without selection or input pagination, when a target could qualify more than once,
a correlated `EXISTS` tests for a match using the target row itself. Fixed
selection or input pagination stages IDs in a materialized SQL CTE; quantified
MATCH collects them before the DML. Both recheck mutable target conditions on the current row without
recomputing which witnesses qualified under the MATCH snapshot. A target that
fails recheck is skipped rather than replaced.
All pattern nodes and edges, including anonymous
elements and intermediate nodes, must be visible under RLS. No private
adjacency or privileged candidate pass is used. The graph check requires USAGE and SELECT on graph metadata,
nodes and edges, even for node-only work. The DML additionally requires the
ordinary target UPDATE on the changed columns (`properties`, node `labels`,
or edge `label`)
or DELETE privileges and enforces USING,
WITH CHECK, FORCE RLS, BYPASSRLS and `row_security` normally.

Writes use standard VOLATILE SPI command snapshots, not the read API's retained
caller-statement snapshot. Under READ COMMITTED, internal commands can see
preceding writes when SQL dependencies enforce evaluation order; do not rely on
sibling expressions' evaluation order. A waiting UPDATE rechecks the predicate
against the concurrent winner for the target row, including when reading
its properties as SET sources. Non-target witnesses and property sources
are read under the command snapshot and are not locked for writing.
Old REPEATABLE READ snapshots can instead raise
`40001`; deadlocks and serialization failures are surfaced for caller retry.
Read-only transactions reject writes. IDs/endpoints, native MVCC/TOAST/WAL and
the heap-layout tuples native writes store at `wal_level = logical` are unchanged.
Node deletion remains RESTRICT, not cascade (`23001` for the PostgreSQL 18
RESTRICT check); even hidden referencing edges can prevent node deletion.

No internal commit or swallowed error is introduced. Constraint/policy errors,
resource errors and cancellation roll back all changes made by the failed
statement, including when a grouping or result error occurs after the DML
has completed. Normal caller transactions/savepoints still apply.
As with ordinary SQL, successful function execution is not transaction commit.

## Resource contract and acceptance

`max_mutations` counts actual target rows updated/deleted, including edges
deleted by `DETACH DELETE`, **before grouping and DISTINCT**.
No-op property updates still count; rows suppressed by a BEFORE trigger do not.
Exceeding either mutation or final-output bounds raises `54000`, never truncates
or leaves partial writes. An outer SQL LIMIT cannot bypass these checks once
the materialized function is invoked; LIMIT 0 can avoid invoking it altogether.
Bounds are per invocation, not per outer query or transaction.

A streaming SPI destination receiver checks each RETURNING row instead of
buffering an unbounded SPI result first. Grouped writes buffer the checked
input in a spillable tuplestore for PostgreSQL aggregation. Ungrouped terminal
`DISTINCT` uses tuplesort; the materialized output also uses a spillable tuplestore.
`work_mem`, `temp_file_limit`, allocation errors and statement cancellation keep
their normal behavior. The affected-entity ceiling is not a bound on scanned
rows, trigger side effects, bytes, temporary I/O, lock waits or execution time.
Configure PostgreSQL timeouts and operational resource limits separately.

`query_mutations` covers new/deleted images, simultaneous property copies,
property-map parameters and their null, RLS, and graph type rules,
both directions, self-loops, connected matches, fan-out without
duplicated writes, wrong-API/type rejection,
independent bounds despite outer LIMIT/DISTINCT, rollback after partial writes
and post-DML errors, RESTRICT, trigger rewrites/suppression, same-statement write
visibility, deleted native TOAST values, real spill and cancellation/reuse. `query_mutations_rls` covers
minimal DML grants, hidden nodes/edges including path witnesses, WITH CHECK,
owner/FORCE/BYPASS and `row_security = off`. Quantified cases verify duplicate-target
reduction, exact state ceilings, and an explicit ceiling above the default.
Shortest cases verify pairwise ties, WHERE order,
and exclusion of hidden shortcuts before selection.
`storage_query_mutations` verifies
blocked concurrent target predicate rechecks, row images used by property
copies, no shortest reselection after a failed target recheck, and old-snapshot
serialization errors.

Multiple targets in `SET`/`REMOVE` or quantified deletes, schema-typed property
storage, graph values, and graph-specific CBO/Custom Scan remain deferred.
This is feature-specific correctness acceptance, not full GQL conformance or
hundred-million-node performance validation.
