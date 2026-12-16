# Development and Testing

## Baseline

- Apple Silicon and macOS 26 or later.
- Apple Container 1.7.1 or later; install the official distribution using
  [Apple's instructions](https://github.com/apple/container).
- Host tools: `make` and a POSIX shell. Host PostgreSQL, Docker, and Compose
  are not needed.
- PostgreSQL 18.7, C, and PGXS. The default development base is the official
  `docker.io/library/postgres:18.7-bookworm` OCI image.
- PostgreSQL's Perl TAP modules and `libipc-run-perl` are installed in the
  development image, not on the host.

```sh
container system start --enable-kernel-install
make test
```

The first command starts the user's Container services and may download Apple's
recommended Linux kernel. The first build also downloads the base image and
Debian/PGDG build packages. These are shared runtime/cache resources; the project
never stops the global services or prunes unrelated containers/images.

## Commands

| Command | Behavior |
| --- | --- |
| `make help` | Show local commands; no runtime or host PostgreSQL needed |
| `make image` | Build and retain a development image with the extension installed |
| `make test-base-image TEST_BASE_IMAGE=...` | Build and retain a toolchain-only image for repeated tests |
| `make test` | Build, start a fresh private cluster, and run PGXS `installcheck`; remove the temporary image or reuse `TEST_BASE_IMAGE` |
| `make test-formal-engine` | With the [pinned Lean toolchain](../formal/README.md), compare model results to the engine in a fresh private cluster |
| `make test-unicode UNICODE_DATA_DIR=...` | Verify Unicode 16.0 normalization, full case mappings, identifier boundaries, and decimal digits in `gql.request` |
| `make test-uca UNICODE_DATA_DIR=...` | Verify ICU's CLDR 46 root ordering and Unicode 16.0 canonical equivalence through `gql.uca_compare`; use Trixie |
| `make bench-expand` | [Compare the two expansion strategies](phase_2o_expand_benchmark_en.md) on a fresh synthetic graph |
| `make bench-rls` | [Measure node and edge RLS cost](phase_2r_rls_benchmark_en.md) on a fresh synthetic graph |
| `make compare-images` / `make compare-smoke` | Prepare [Neo4j and Apache AGE on ARM64](engine_comparison_en.md) and check matched shortest-path cases |
| `make bench-patterns` | Compare [synthetic read patterns](engine_comparison_en.md#synthetic-read-pattern-benchmark) across all three engines |
| `make bench-transactions` | Compare [committed graph transaction throughput and latency](engine_comparison_en.md#concurrent-graph-transaction-benchmark) at 1, 4 and 8 connections |
| `make bench-shortest` | Measure [warm bounded shortest-path latency](engine_comparison_en.md#bounded-shortest-path-benchmark) in pggql, Neo4j, and Apache AGE |
| `make bench-shortest-rls` | Measure [node and edge RLS cost for pggql's shortest-path BFS](engine_comparison_en.md#rls-cost-in-fixed-endpoint-bfs) under the same reader role; use `SHORTEST_DIRECTION=either` to follow edges in both directions |
| `make psql` | Build, start a fresh private cluster, and open interactive psql |
| `make shell` | Build and open a non-root shell; no database starts automatically |

For the state budget and the migration from legacy traversal settings, see the
[shortest-path execution contract](phase_2d_shortest_en.md#execution-and-resource-contract).

For `make test-unicode`, put `DerivedCoreProperties.txt`, `NormalizationTest.txt`,
`SpecialCasing.txt`, and `UnicodeData.txt` from the official [Unicode 16.0.0 UCD](https://www.unicode.org/Public/16.0.0/ucd/)
in a local directory and pass its path as `UNICODE_DATA_DIR`. The target uses
Python 3.9 or later and checks the published files against pinned SHA-256 digests.
It regenerates the XID header without changing it. In a disposable UTF-8
PostgreSQL cluster it checks normalization and full, context-independent
upper/lower mapping, including strings with U+0000. It submits bare aliases
with code points at and around each XID range boundary in both leading and
continuation positions, and checks decimal digit values against `UnicodeData.txt`.
It does not test UTS #10 collation.

For `make test-uca`, add CLDR 46's
[`CollationTest_CLDR_NON_IGNORABLE.txt`](https://raw.githubusercontent.com/unicode-org/cldr/release-46/common/uca/CollationTest_CLDR_NON_IGNORABLE.txt)
to the directory containing Unicode 16.0 `NormalizationTest.txt`. This target
also checks the input files' SHA-256 digests. It verifies all three UCA weight
levels and tests that GQL uses code-point comparisons even when the disposable
database defaults to a conflicting ICU order. Use PostgreSQL 18.7 Trixie
with ICU 76.1 as the reference for tests covering all three synchronized
Unicode annexes and standards. The default Bookworm image has older ICU data.

```sh
make test-base-image TEST_BASE_IMAGE=pggql-test-base:pg18-trixie \
  PG_IMAGE=docker.io/library/postgres:18.7-trixie
make test test-unicode test-uca UNICODE_DATA_DIR=/path/to/data \
  TEST_BASE_IMAGE=pggql-test-base:pg18-trixie
```

Native builds against PostgreSQL built with ICU also need the matching ICU
development headers and libraries (`libicu-dev` on Debian). The development
image installs them automatically.

`make psql` requires `CREATE EXTENSION pg_gql;` before calling `gql.version()`.
Exit psql with `\q`; the cluster is shut down and the container is removed.
There is no persistent development database in this bootstrap.

The development image used by `make shell` contains a source snapshot.
Binaries and regression outputs stay inside the container. Failed runs print
server logs, SQL/isolation differences, and TAP log tails before returning a
nonzero exit status. To inspect interactively, use `make shell`, then run:

```sh
sh tools/test-container.sh
```

The shell keeps the container available until you exit it; regression output is
in `/workspace/results/`, `output_iso/`, and `tmp_check/log/`, with differences
in `regression.diffs` or `output_iso/regression.diffs` when present. The test
runner and TAP harness stop their databases even on test failure.

## Isolation and resources

Test guests default to 2 CPUs and 2 GiB of VM memory:

```sh
make test CPUS=4 MEMORY=4g
make test TEST_BASE_IMAGE=pggql-test-base:pg18-bookworm
```

Test image builds reuse the existing BuildKit CPU and memory allocation,
or use the Apple Container defaults if there is no builder.

### Test image retention

`make test`, `make test-formal-engine`, `make test-unicode`, and `make test-uca`
build a toolchain-only image with a unique `pggql-test` tag by default.
They mount the current source and test inputs read-only, copy them into the
disposable guest, then build and install there before running tests as `postgres`.
The runner deletes only the temporary tag after the guest is removed, whether
the test succeeds or fails. If cleanup is interrupted or cannot verify that
the guest is gone, check `container list -a` before running
`container image delete` with the exact temporary tag reported by the runner.
Do not prune shared resources.

For repeated runs, build one cache per PostgreSQL/distribution configuration
with `make test-base-image TEST_BASE_IMAGE=pggql-test-base:pg18-bookworm`,
then pass that same tag to the tests. An existing compatible development image
can also serve as `TEST_BASE_IMAGE`. In this mode the selected image determines
the PostgreSQL and ICU versions; `PG_IMAGE` only applies to image builds.
The runner does not invoke BuildKit or delete the supplied tag.
`make image`, interactive commands, and benchmarks retain their images.
Use distinct `IMAGE` tags when building retained development images for
concurrent worktrees; test guests and temporary tags already have unique names.
`container system df` shows image and container storage separately. Deleting
a tag does not guarantee recovery of its displayed size: layers may be shared
or retained in the builder cache, which is not pruned.

Tests run as the image's `postgres` OS user. Local socket authentication is
`trust` **only inside the disposable, private test VM**, TCP listening is
disabled, and no ports or writable host directories are published. The
SQL/isolation cluster rejects host authentication; TAP replication uses private
Unix sockets.
Durability (`fsync`) remains enabled. Do not repurpose this
configuration for a persistent or production server.

The root `Makefile` is the Apple Container entry point; `Makefile.pgxs` is the
native extension build:

```sh
make -f Makefile.pgxs
make -f Makefile.pgxs install
make -f Makefile.pgxs installcheck
```

Those commands require PostgreSQL 18.7 server headers/PGXS and a running test
server for `installcheck`. Override `PG_CONFIG` when several installations exist.
`installcheck` recreates its regression database; never point it at a production
server. Use `make test` for normal development.

## Versions and reproducibility

Override the base with `make image PG_IMAGE=...`. Only PostgreSQL 18.7 images
compatible with the Debian-based Containerfile are supported. The native source
guard rejects unaudited headers, and library initialization rejects a mismatched
runtime. A patch-level image tag is selected, but registry tags and
APT repositories are not immutable locks; builds may pick up package updates.
For release reproducibility, record the base digest, development-image digest,
and installed package versions, and define an APT snapshot policy.

```sh
container image inspect pggql-dev:pg18
container run --rm pggql-dev:pg18 dpkg-query -W
```

The installed runtime and headers must both be PostgreSQL 18.7. The adapted
sources under `src/native/pg/` retain the PostgreSQL License and upstream
copyrights. Before upgrading, merge relevant upstream fixes and rerun native,
isolation and recovery acceptance; do not merely relax the version guards.
Independent integration code remains MIT.

## Test growth and CI

The `bootstrap` regression case exercises extension creation, C library loading,
library/SQL version agreement, and removal. The `graphid` case exercises the
[Phase 1a type contract](phase_1a_graphid_en.md), including index integration,
binary COPY, and rejected input. Neither is a graph storage, GQL, isolation,
or recovery test. The additional [Phase 1b suites](phase_1b_reference_en.md)
exercise a test-only heap oracle: reference traversal/integrity, isolation
permutations, crash recovery, and logical dump/restore. Their success does not
establish native graph storage support. The separate
[installed native storage suites](phase_1_storage_en.md) cover the actual graph APIs,
AMs, permissions/RLS, bounded adjacency/compaction, oracle equivalence,
concurrency, maintenance and resource errors.
Directory tests cover sparse-ID packing, bounded split/merge work, old-reader
retention and late arrivals during publication.
`storage_native` inspects physical native frames and TOAST ownership, and covers
COPY, HOT/non-HOT updates, speculative writes, expression/concurrent indexes,
CLUSTER/VACUUM FULL, bitmap/TID/sample scans, actual parallel workers, JIT and DDL
rejection. `test/t/002_storage.pl` adds process-crash recovery, logical restore,
`pg_basebackup`, hot-standby reads/promotion, and archive PITR, including chunk
publication, directory splits/merges, RLS and persisted native frames/TOAST across
replay, restore and standby. At `wal_level = logical`, native mutations store
logical-decodable heap-layout tuples, checked with `test_decoding`; a logical
replication subscriber is not yet validated. Small test VMs do not establish hundred-million-node
capacity or numerical performance targets.

The [Phase 2a query suite](phase_2a_query_en.md) adds parser/analyzer/execution
cases, exact resource boundaries, real tuplestore spill and error cleanup.
ACL/RLS suites also exercise the GQL entry point. `storage_query_visibility`
checks READ COMMITTED and old snapshots across native-edge replacement/VACUUM;
TAP adds GQL lock cancellation/reuse and toasted-property reads.
The [Phase 2b `query_paths` suite](phase_2b_paths_en.md) adds explicit path modes,
zero-hop/cycle/multiset rules, exact hop/state/argument boundaries, TOAST values,
real DISTINCT-sort spill and cyclic-query cancellation with same-backend reuse.
`storage_query_paths_visibility` extends snapshot/VACUUM checks to multi-hop paths.
The [Phase 2c `query_path_metadata` suite](phase_2c_path_metadata_en.md) adds
named paths, ordered arrays, strict integer/array conversions, mode-specific edge
sequences and array spill/DISTINCT. Tenant/isolation suites assert complete
visible arrays and old-snapshot path lengths/IDs across replacement/VACUUM.
The [Phase 2d `query_shortest` suite](phase_2d_shortest_en.md) adds pairwise
ALL/ANY SHORTEST, tie/WHERE order, exact state/output limits, spill/cancellation
cleanup and RLS-hidden shortcuts/intermediates. `storage_query_shortest_visibility`
checks changing shortest lengths and arrays across replacement/VACUUM and old snapshots.
The [Phase 2e mutation suites](phase_2e_mutations_en.md) add typed SET/REMOVE/DELETE,
independent affected/output bounds, atomic rollback after partial writes and
post-DML errors, trigger images, spill/cancellation, and invoker ACL/RLS writes.
Connected fixed matches test repeated witnesses, either direction and target-only
projection. SET tests cover simultaneous property copies, missing/null removal,
and scope. `storage_query_mutations` checks waiting UPDATE predicate rechecks,
property-source row versions, and old-snapshot serialization failures.
Quantified mutations also test state-budget failures before DML, reduction
to distinct target IDs, shortest ties and WHERE order, and exclusion of hidden
shortcuts. The isolation schedule checks that a failed target recheck does not
cause shortest reselection.
The [Phase 2f INSERT suites](phase_2f_insert_en.md) cover directed pattern
creation, independent input/mutation/output bounds for batches, typed
images, per-binding JSONB property copies, savepoint rollback, and invoker
ACL/SELECT/INSERT policies. Quantified inputs exercise exact state limits,
multiple paths to one endpoint pair, zero hops, and matched path projections.
Segmented inputs also test split reduction, distinct group bindings, and
property copies from fixed segments across repeated subpaths.
Shortest inputs test ties, WHERE after selection, binding limits, a spilling
sort, and exclusion of RLS-hidden shortcuts.
Isolation checks endpoint deletion under READ COMMITTED and REPEATABLE READ
including a batch that fails before allocating IDs, and preservation of a
matched edge's copied property or a selected shortest path after concurrent deletion.
The [Phase 2g typed properties suite](phase_2g_property_types_en.md) tests exact
scalar result/parameter types, fractional and overflow rejection, decimal
comparison, native TOAST, casts after quantified path selection and WHERE,
RLS-visible casts and failed-write rollback.
The [Phase 2h label suite](phase_2h_node_labels_en.md) covers label validation,
Boolean label expressions, indexed matching, path-state bounds and invoker
ACL/RLS. `storage_query_mutations` checks label re-evaluation after a concurrent
update. Native storage tests
check labels across COPY, rewrite, logical restore, standby replay and PITR.
The [Phase 2i property constraint suite](phase_2i_property_constraints_en.md)
checks native and GQL writes, required/optional types, RLS and transactional
DDL. Isolation covers validation against a concurrent repair and concurrent
enforced writes; TAP verifies constraint enforcement after logical restore.
The [Phase 2j fixed path suite](phase_2j_fixed_paths_en.md) checks mixed
directions, repeated bindings, per-path mode rules in reads and write inputs,
exact term/output limits, and tenant visibility at every position. Isolation
covers edge replacement and VACUUM across snapshots.
The same SQL suite covers [Phase 2k connected patterns](phase_2k_connected_patterns_en.md):
transitive binding, per-path metadata, output multiplicity, limits and RLS on every branch.
[Phase 2l either-direction terms](phase_2l_either_direction_en.md) also exercise
both endpoint orders, self-loop multiplicity, shared edge identities, and RLS
in both orientations.
[Phase 2m Boolean WHERE](phase_2m_boolean_where_en.md) is covered across the
read, path, shortest and INSERT suites, including precedence, nulls, seed
and state boundaries, and required INSERT anchors.
[Phase 2n Chunk Expand](phase_2n_chunk_expand_en.md) compares both execution
routes, tests RLS fallback, and exercises compaction across snapshots and
empty-neighborhood SSI conflicts with chunk expansion enabled.
[Phase 2s either-direction quantified paths](phase_2b_paths_en.md) exercise
both expansion routes, self-loops, mixed traversal directions, path modes,
shortest ties, RLS in each orientation, and compaction across snapshots.
[Phase 2t SIMPLE paths](phase_2b_paths_en.md) check terminal cycle closure,
edge reversal and exact prefix limits on both routes.
[Phase 2u inline node predicates](phase_2m_boolean_where_en.md) exercise
shared fixed nodes, quantified seeds and endpoints, shortest order and RLS.
[Phase 2w inline edge predicates](phase_2m_boolean_where_en.md#phase-2w-inline-edge-predicates)
exercise repeated edge bindings, per-hop admission on both expansion routes,
and shortest selection with RLS and exact state budgets.
The [feature and test matrix](phase_2_features_en.md) links the supported
ISO/IEC 39075:2024 features and their limits to the corresponding acceptance cases.

The default extension version is `1.0.0` (`sql/pg_gql--1.0.0.sql`), with an
upgrade script from `0.1.0` (`sql/pg_gql--0.1.0--1.0.0.sql`).

Add SQL cases under `test/sql/` and expected results under `test/expected/`.
Register them in `Makefile.pgxs`. Isolation templates are in `test/specs/`;
PGXS generates `.spec` files by prepending the matching `test/reference/graph.sql`
or `test/storage/graph.sql` fixture according to the spec prefix.
TAP tests are in `test/t/`. Preserve the exact whitespace of expected outputs.
Extend the [design review](design_review_en.md) coverage with each native
concurrent/storage/recovery implementation rather than assuming the heap
reference tests validate it.

Automated GitHub Actions workflows under `.github/workflows/` run on Docker on
`ubuntu-24.04` and cover PostgreSQL 18 & 19 builds and test suites (`ci.yml`),
static analysis, ASan/UBSan, CodeQL, and Gitleaks (`security.yml`), release
gating and `.deb` / PGXN packaging (`release.yml`), and multi-architecture
(`linux/amd64`, `linux/arm64`) Docker Hub publishing (`docker-publish.yml`).
