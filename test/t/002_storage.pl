# SPDX-License-Identifier: MIT

use strict;
use warnings;

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('storage');
$primary->init(allows_streaming => 1, has_archiving => 1);
$primary->append_conf('postgresql.conf', qq(
listen_addresses = ''
fsync = on
full_page_writes = on
synchronous_commit = on
));
$primary->start;
$primary->safe_psql('postgres', q(
    CREATE EXTENSION pg_gql;
    CREATE FUNCTION public.native_info(regclass, tid) RETURNS jsonb
    AS '$libdir/pg_gql', 'pg_gql_test_native_info' LANGUAGE C STRICT;
    REVOKE ALL ON FUNCTION public.native_info(regclass,tid) FROM PUBLIC;
    SELECT gql.create_graph('durable');
    SELECT gql.create_node('durable') FROM generate_series(1, 2);
    SELECT setval('durable.id_seq', 9);
    CHECKPOINT;
));

my $writer = $primary->background_psql('postgres');
$writer->query_safe(q(
    BEGIN;
    SELECT gql.create_edge('durable', '2', '1', 'UNCOMMITTED');
));
is($primary->safe_psql('postgres',
        q(SELECT gql.create_edge('durable', '1', '2', 'COMMITTED'))),
    '11', 'committed edge uses the graph-wide allocator');
$primary->stop('immediate');
$primary->start;
$writer->reconnect_and_clear;
is($writer->query_safe(
        q(SELECT count(*) FROM durable._ids WHERE id::bigint = 10)),
    '0', 'uncommitted identity and edge are absent after WAL replay');
$writer->quit;

my $out_walk = q(
    SELECT depth, node_id, edge_ids FROM gql.walk('durable', '1', 3)
    ORDER BY depth, edge_ids
);
my $in_walk = q(
    SELECT depth, node_id, edge_ids FROM gql.walk('durable', '2', 3, 'in')
    ORDER BY depth, edge_ids
);
my $before_out = "0|1|{}\n1|2|{11}";
my $before_in = "0|2|{}\n1|1|{11}";
is($primary->safe_psql('postgres', $out_walk), $before_out,
    'outgoing adjacency survives an immediate restart');
is($primary->safe_psql('postgres', $in_walk), $before_in,
    'incoming adjacency agrees with recovered edge authority');
is($primary->safe_psql('postgres', q(
        SELECT (public.native_info('durable.edges', ctid)->>'tag')::int
        FROM durable.edges WHERE id::bigint = 11
    )), '34', 'WAL replay restores a native edge body, not an ordinary heap tuple');

$primary->safe_psql('postgres', q(
    DO $$
    DECLARE
        remainder integer;
    BEGIN
        PERFORM gql.create_graph('directory');
        PERFORM gql.create_node('directory') FROM generate_series(1,2);
        FOR remainder IN 10..11 LOOP
            WITH reserved AS (
                INSERT INTO directory._ids (id, kind)
                SELECT (i::bigint * 1000000000 + remainder)::gql.graphid, 'e'
                FROM generate_series(1,256) AS i RETURNING id
            )
            INSERT INTO directory.edges (id, source, target, label)
            SELECT id, '1', '2', 'DIRECTORY' FROM reserved;
            IF remainder = 10 THEN
                PERFORM gql.compact('directory');
            END IF;
        END LOOP;
    END;
    $$;
));
my $directory_state = q(
    SELECT
        (SELECT count(*) FROM directory._adj_base),
        (SELECT count(*) FROM directory._adj_delta),
        (SELECT count(*) FROM gql.walk('directory', '1', 1) WHERE depth = 1),
        (SELECT count(*) FROM gql.walk('directory', '2', 1, 'in') WHERE depth = 1)
);
my $compactor = $primary->background_psql('postgres');
$compactor->query_safe(q(
    BEGIN;
    SELECT gql.compact('durable');
    SELECT gql.compact('directory');
));
$primary->stop('immediate');
$primary->start;
$compactor->reconnect_and_clear;
$compactor->quit;
is($primary->safe_psql('postgres', $out_walk), $before_out,
    'crash before compaction commit retains the previous delta');
is($primary->safe_psql('postgres',
        q(SELECT count(*) FROM durable._adj_base)),
    '0', 'uncommitted chunk publication is not exposed after replay');
is($primary->safe_psql('postgres', $directory_state), '2|512|512|512',
    'crash before directory split commit retains old chunks and both deltas');
$primary->safe_psql('postgres', q(
    SELECT gql.compact('durable');
    SELECT gql.compact('directory');
    CREATE ROLE gql_recovery_reader;
    GRANT USAGE ON SCHEMA gql, durable TO gql_recovery_reader;
    GRANT SELECT ON ALL TABLES IN SCHEMA durable TO gql_recovery_reader;
    ALTER TABLE durable.nodes ENABLE ROW LEVEL SECURITY;
    ALTER TABLE durable.edges ENABLE ROW LEVEL SECURITY;
    CREATE POLICY visible_node ON durable.nodes USING (id::bigint = 1);
    CREATE POLICY visible_edge ON durable.edges USING (true);
));
$primary->stop('immediate');
$primary->start;
is($primary->safe_psql('postgres', $out_walk), $before_out,
    'committed compressed chunks survive crash recovery');
is($primary->safe_psql('postgres',
        q(SELECT count(*) FROM durable._adj_delta)),
    '0', 'committed compaction retires its delta atomically');
is($primary->safe_psql('postgres', $directory_state), '4|0|512|512',
    'committed directory split and dense payloads survive crash recovery');
my $rls_walk = q(
    SET ROLE gql_recovery_reader;
    SELECT depth, node_id, edge_ids FROM gql.walk('durable', '1', 3)
    ORDER BY depth, edge_ids
);
is($primary->safe_psql('postgres', $rls_walk), '0|1|{}',
    'recovered RLS traversal does not expose a hidden endpoint');

$primary->safe_psql('postgres', q(
    SELECT gql.set_properties('durable', '1', jsonb_build_object(
        'payload', (SELECT string_agg(md5(i::text), '')
                    FROM generate_series(1, 3000) AS i)));
    UPDATE durable.nodes SET labels = ARRAY['Durable','Source'] WHERE id::bigint = 1;
    ALTER TABLE durable.nodes ADD CONSTRAINT durable_payload_type
        CHECK (CASE WHEN labels @> ARRAY['Durable']
                    THEN gql.property_satisfies(properties->'payload', 'pg_catalog.text', true)
                    ELSE true END);
    VACUUM (FREEZE, ANALYZE) durable.edges;
    REINDEX TABLE durable.edges;
    SELECT gql.execute_ddl(
        'CREATE GRAPH TYPE IF NOT EXISTS people_source {
            (:Person IMPLIES :Active {name :: STRING NOT NULL}), (:Other {name :: STRING}),
            (:Person)-[:KNOWS {since :: INTEGER}]->(:Person),
            (:Other)-[:KNOWS {since :: INTEGER}]->(:Other)
        }');
    SELECT gql.execute_ddl('CREATE GRAPH TYPE people AS COPY OF people_source');
    SELECT gql.execute_ddl('DROP GRAPH TYPE people_source');
    SELECT gql.execute_ddl('CREATE GRAPH "typed" TYPED people');
    SELECT * FROM gql.execute('typed',
        'INSERT (n:Person&Active {name: ''Ada''}) RETURN GRAPH_ID(n)') AS t(id gql.graphid);
    SELECT gql.create_edge('typed', '1', '1', 'KNOWS', '{"since":2024}');
    SELECT * FROM gql.execute('typed', 'INSERT p = (n:Other)-[:KNOWS]->(n) RETURN PATH_LENGTH(p)')
        AS t(hops int);
    SELECT gql.execute_ddl('CREATE GRAPH inference_source ANY');
    SELECT * FROM gql.execute('inference_source',
        'INSERT (:Person {score: 0.125})-[e:POINTS]->() RETURN GRAPH_ID(e)') AS t(id gql.graphid);
    SELECT gql.execute_ddl('CREATE GRAPH TYPE inferred_type LIKE inference_source');
    SELECT gql.execute_ddl('CREATE GRAPH inferred_graph LIKE inference_source');
    SELECT gql.execute_ddl('DROP GRAPH inference_source');
    SELECT gql.execute_ddl('CREATE GRAPH ' || repeat('longname', 15) || '1234567 ANY');
    SELECT value FROM gql.execute(repeat('longname', 15) || '1234567',
        'INSERT (n:Tag {payload: ''restored''}) RETURN CAST(n.payload AS STRING)') AS t(value text);
));
my $property_hash = q(
    SELECT md5(properties->>'payload') FROM gql.nodes('durable')
    WHERE id::bigint = 1
);
my $before_hash = $primary->safe_psql('postgres', $property_hash);
$primary->safe_psql('postgres', 'VACUUM (FREEZE) durable.nodes');
my $native_toast = q(
    SELECT public.native_info('durable.nodes', ctid)->>'external'
    FROM durable.nodes WHERE id::bigint = 1
);
is($primary->safe_psql('postgres', $native_toast), 'true',
    'native node body references its own PostgreSQL TOAST relation');

my $scalar_payload = q(decode(repeat('00f09f9880', 32768), 'hex'));
my $scalar_file = $primary->basedir . '/property_scalar.copy';
my $invalid_scalar_file = $primary->basedir . '/invalid_property_scalar.copy';
$primary->safe_psql('postgres', qq(
    CREATE TABLE durable.scalar_transport (id integer PRIMARY KEY, value gql.property_scalar);
    ALTER TABLE durable.scalar_transport ALTER COLUMN value SET STORAGE EXTERNAL;
    INSERT INTO durable.scalar_transport VALUES
        (1, gql.pack_property_scalar(false)),
        (2, gql.pack_property_scalar(0)),
        (3, gql.pack_property_scalar('-0'::float8)),
        (4, gql.pack_property_scalar($scalar_payload));
    COPY durable.scalar_transport TO '$scalar_file' (FORMAT binary);
    TRUNCATE durable.scalar_transport;
    COPY durable.scalar_transport FROM '$scalar_file' (FORMAT binary);
    COPY (SELECT 5, decode('137ff8000000000000', 'hex'))
        TO '$invalid_scalar_file' (FORMAT binary);
    DO \$\$ BEGIN
        COPY durable.scalar_transport FROM '$invalid_scalar_file' (FORMAT binary);
        RAISE EXCEPTION 'binary COPY accepted a NaN property scalar';
    EXCEPTION WHEN invalid_binary_representation THEN NULL;
    END \$\$;
));
my $scalar_check = qq(
    SELECT count(*) = 4 AND bool_and(CASE id
        WHEN 1 THEN truth IS FALSE AND num_nonnulls(whole, approximate, utf8) = 0
        WHEN 2 THEN whole = 0 AND num_nonnulls(truth, approximate, utf8) = 0
        WHEN 3 THEN float8send(approximate) = decode('8000000000000000', 'hex')
            AND num_nonnulls(truth, whole, utf8) = 0
        WHEN 4 THEN utf8 = $scalar_payload AND num_nonnulls(truth, whole, approximate) = 0
        ELSE false
    END IS TRUE)
    FROM durable.scalar_transport CROSS JOIN LATERAL gql.unpack_property_scalar(value)
);
is($primary->safe_psql('postgres', $scalar_check), 't',
    'binary COPY preserves typed scalar values and rejects malformed frames');

my $map_file = $primary->basedir . '/property_map.copy';
my $bad_map_file = $primary->basedir . '/invalid_property_map.copy';
$primary->safe_psql('postgres', qq(
    CREATE TABLE durable.map_transport (
        id gql.graphid PRIMARY KEY,
        properties gql.property_map NOT NULL,
        labels text[] NOT NULL DEFAULT '{}',
        kind text GENERATED ALWAYS AS ('n'::text) STORED
    ) USING graph_node_am;
    ALTER TABLE durable.map_transport ALTER COLUMN properties SET STORAGE EXTERNAL;
    INSERT INTO durable.map_transport (id, properties)
    VALUES ('1', gql.pack_property_map(ARRAY['payload', 'number', 'explicit_null'],
                ARRAY[gql.pack_property_scalar($scalar_payload),
                      gql.pack_property_scalar('-0'::float8), NULL]));
    COPY durable.map_transport (id, properties, labels) TO '$map_file' (FORMAT binary);
    TRUNCATE durable.map_transport;
    COPY durable.map_transport (id, properties, labels) FROM '$map_file' (FORMAT binary);
    COPY (SELECT '2'::gql.graphid, decode('01ffffffff', 'hex'), ARRAY[]::text[])
        TO '$bad_map_file' (FORMAT binary);
    DO \$\$ BEGIN
        COPY durable.map_transport (id, properties, labels) FROM '$bad_map_file' (FORMAT binary);
        RAISE EXCEPTION 'binary COPY accepted a malformed property map';
    EXCEPTION WHEN invalid_binary_representation THEN NULL;
    END \$\$;
));
my $map_check = qq(
    SELECT count(*) = 1 AND bool_and(
        u.utf8 = $scalar_payload AND float8send(f.approximate) = decode('8000000000000000', 'hex')
        AND gql._property_map_cardinality(properties) = 3
        AND gql.get_property_scalar(properties, 'explicit_null') IS NULL
        AND (public.native_info('durable.map_transport', ctid) @> '{"tag":65,"external":true}') IS TRUE
    )
    FROM durable.map_transport,
        LATERAL gql.unpack_property_scalar(gql.get_property_scalar(properties, 'payload')) AS u,
        LATERAL gql.unpack_property_scalar(gql.get_property_scalar(properties, 'number')) AS f
);
is($primary->safe_psql('postgres', $map_check), 't',
    'binary COPY preserves a NULL property member in a native typed map and rejects invalid indexes');

$primary->safe_psql('postgres', q(
    DO $$
    DECLARE
        node_id gql.graphid;
        edge_id gql.graphid;
    BEGIN
        PERFORM gql.request('CREATE GRAPH typed_durable ANY');
        INSERT INTO typed_durable._ids (kind) VALUES ('n') RETURNING id INTO node_id;
        INSERT INTO typed_durable.nodes (id, properties)
            SELECT node_id, properties FROM durable.map_transport;
        INSERT INTO typed_durable._ids (kind) VALUES ('e') RETURNING id INTO edge_id;
        INSERT INTO typed_durable.edges (id, source, target, label, properties, directed)
            SELECT edge_id, node_id, node_id, 'Undirected', properties, false FROM durable.map_transport;
    END;
    $$;
));
my $managed_map_check = qq(
    SELECT count(*) = 1 AND bool_and(
        u.utf8 = $scalar_payload AND float8send(f.approximate) = decode('8000000000000000', 'hex')
    )
    FROM gql.query('typed_durable', 'MATCH (n) RETURN n.payload, n."number"')
        AS q(payload gql.property_scalar, value_col gql.property_scalar),
        LATERAL gql.unpack_property_scalar(q.payload) AS u,
        LATERAL gql.unpack_property_scalar(q.value_col) AS f
);
is($primary->safe_psql('postgres', $managed_map_check), 't',
    'GQL projects typed graph data in a new session without enabling typed creation');
my $orientation_check = qq(
    SELECT count(*) = 1 AND bool_and(NOT (q.e).directed AND u.utf8 = $scalar_payload)
    FROM gql.query('typed_durable', 'MATCH ()-[e]-() RETURN e') AS q(e gql.typed_edge_value),
        LATERAL gql.unpack_property_scalar(gql.get_property_scalar((q.e).properties, 'payload')) AS u
);
my $incarnations = q(
    SELECT n._incarnation, e._incarnation
    FROM typed_durable.nodes n CROSS JOIN typed_durable.edges e
);
my $before_incarnations = $primary->safe_psql('postgres', $incarnations);
$primary->safe_psql('postgres', 'VACUUM FULL typed_durable.nodes');
$primary->safe_psql('postgres', 'VACUUM FULL typed_durable.edges');
is($primary->safe_psql('postgres', $orientation_check), 't',
    'native tuple rewrite preserves edge orientation and toasted properties');
is($primary->safe_psql('postgres', $incarnations), $before_incarnations,
    'native tuple rewrite preserves node and edge incarnations');

my $dump = $primary->basedir . '/storage.dump';
$primary->command_ok(
    ['pg_dump', '--format=custom', '--file', $dump,
     '--dbname', $primary->connstr('postgres')],
    'dump extension, user graph metadata, access methods, and sequence');
$primary->safe_psql('postgres', 'CREATE DATABASE restored_storage');
$primary->command_ok(
    ['pg_restore', '--exit-on-error', '--dbname',
     $primary->connstr('restored_storage'), $dump],
    'restore user graph relations without calling create_graph');
is($primary->safe_psql('restored_storage', $out_walk), $before_out,
    'logical restore preserves graph identity, methods, and traversal');
is($primary->safe_psql('restored_storage', $property_hash), $before_hash,
    'logical restore preserves toasted properties');
is($primary->safe_psql('restored_storage', $native_toast), 'true',
    'COPY restore reconstructs native TOAST references');
is($primary->safe_psql('restored_storage', $scalar_check), 't',
    'logical restore preserves scalar types, negative zero and toasted UTF-8 with U+0000');
is($primary->safe_psql('restored_storage', $map_check), 't',
    'logical restore reconstructs native typed property maps and TOAST references');
is($primary->safe_psql('restored_storage', $managed_map_check), 't',
    'logical restore preserves the typed graph catalog and GQL properties');
is($primary->safe_psql('restored_storage', $orientation_check), 't',
    'logical restore preserves typed undirected edges and lossless properties');
is($primary->safe_psql('restored_storage', $incarnations), $before_incarnations,
    'logical restore preserves stored node and edge incarnations');
my $label_query = q(
    SELECT labels FROM gql.query('durable',
        'MATCH (n:Durable) RETURN LABELS(n)') AS t(labels text[])
);
is($primary->safe_psql('restored_storage', $label_query), '{Durable,Source}',
    'logical restore preserves native node labels and matching');
is($primary->safe_psql('restored_storage', q(
        SELECT v.value
        FROM gql.graphs AS g CROSS JOIN LATERAL gql.query(g.graph_name,
            'MATCH (n:Tag) RETURN CAST(n.payload AS STRING)') AS v(value text)
        WHERE g.graph_name = repeat('longname', 15) || '1234567'
    )), 'restored', 'logical restore preserves mapped graph names and their data');
is($primary->safe_psql('restored_storage', q(
        SELECT name, since, labels FROM gql.query('typed',
            'MATCH (n:Person)-[e:KNOWS]->(n)
             RETURN CAST(n.name AS STRING), CAST(e.since AS INTEGER), LABELS(n)')
            AS t(name text, since integer, labels text[])
    )), 'Ada|2024|{Active,Person}', 'logical restore preserves closed graph values and implied labels');
is($primary->safe_psql('restored_storage', q(
        DO $$ BEGIN
            PERFORM gql.execute_ddl('DROP GRAPH TYPE people');
            RAISE EXCEPTION 'logical restore lost the graph type dependency';
        EXCEPTION WHEN dependent_objects_still_exist THEN NULL;
        END $$;
        DO $$ BEGIN
            PERFORM gql.execute_ddl('CREATE GRAPH typed_copy TYPED people');
        END $$;
        SELECT hops FROM gql.execute('typed_copy',
            'INSERT p = (a:Person&Active {name: ''Restored''})-[:KNOWS]->(a) RETURN PATH_LENGTH(p)')
            AS t(hops int);
    )), '1', 'logical restore preserves a copied graph type and its graph bindings');
is($primary->safe_psql('restored_storage', q(
        DO $$ BEGIN
            PERFORM gql.execute_ddl('CREATE GRAPH typed_like LIKE "typed"');
        END $$;
        SELECT hops FROM gql.execute('typed_like',
            'INSERT p = (a:Person&Active {name: ''Restored''})-[:KNOWS]->(a) RETURN PATH_LENGTH(p)')
            AS t(hops int);
    )), '1', 'logical restore preserves key label references in the declaration used by LIKE');
is($primary->safe_psql('restored_storage', q(
        DO $$ BEGIN
            PERFORM gql.execute_ddl('CREATE GRAPH inferred_replay LIKE inferred_graph');
            PERFORM gql.execute_ddl('CREATE GRAPH TYPE inferred_copy COPY OF inferred_type');
            PERFORM gql.execute_ddl('CREATE GRAPH inferred_bound TYPED inferred_copy');
        END $$;
        SELECT a._type_declaration = b._type_declaration
           AND position('score DECIMAL' IN a._type_declaration) > 0
        FROM inferred_replay._graph a CROSS JOIN inferred_bound._graph b;
    )), 't', 'logical restore preserves inferred declarations for LIKE and COPY OF');
is($primary->safe_psql('restored_storage', $directory_state), '4|0|512|512',
    'logical restore preserves ordered chunk boundaries and dense payloads');
is($primary->safe_psql('restored_storage', $rls_walk), '0|1|{}',
    'logical restore preserves node policies and secure traversal');
is($primary->safe_psql('restored_storage', q(
        SET ROLE gql_recovery_reader;
        SELECT count(*) FROM durable._adj_base;
    )), '0', 'restored private chunks do not leak topology through broad grants');
is($primary->safe_psql('restored_storage', q(
        SET ROLE gql_recovery_reader;
        SELECT count(*) FROM durable._ids;
    )), '0', 'restored allocation history does not disclose committed entity IDs');
cmp_ok($primary->safe_psql('restored_storage',
        q(SELECT gql.create_node('durable')::bigint)),
    '>', 11, 'restored sequence does not reuse committed IDs');

my $error = '';
isnt($primary->psql('restored_storage',
        q(SELECT gql.set_properties('durable', '1', jsonb_build_object('payload', 30))),
        stderr => \$error), 0, 'restored graph enforces its property type constraint');
like($error, qr/check constraint "durable_payload_type"/,
    'restored property constraint takes the native violation path');
$error = '';
isnt($primary->psql('restored_storage',
        q(UPDATE typed.nodes SET properties = '{"name": "Ada", "extra": 1}'),
        stderr => \$error), 0, 'restored closed graph rejects undeclared properties');
like($error, qr/check constraint "gql_graph_type"/,
    'restored closed node type enforces the declared property set');
$error = '';
isnt($primary->psql('restored_storage', q(UPDATE typed.edges SET label = 'OTHER'),
        stderr => \$error), 0, 'restored closed graph rejects undeclared edge labels');
like($error, qr/check constraint "gql_graph_type"/,
    'restored closed edge type enforces the declared label set');
$error = '';
isnt($primary->psql('restored_storage',
        q(UPDATE typed.nodes SET labels = ARRAY['Other'] WHERE id OPERATOR(gql.=) '1'),
        stderr => \$error), 0, 'restored incident edge prevents changing its endpoint type');
like($error, qr/foreign key constraint "edge_(?:source|target)_type"/,
    'restored composite foreign keys protect endpoint labels');
is($primary->safe_psql('restored_storage', q(
        SELECT string_agg(source_labels::text, ';' ORDER BY id) FROM typed._edge_type_keys
    )), '{Active,Person};{Other}', 'logical restore preserves both directed endpoint variants');
is($primary->safe_psql('restored_storage', q(
        SELECT hops FROM gql.execute('typed',
            'INSERT p = (a:Person&Active {name: ''New''})-[:KNOWS]->(a) RETURN PATH_LENGTH(p)')
            AS t(hops int)
    )), '1', 'restored typed edges accept a valid pattern with a new endpoint');
$error = '';
isnt($primary->psql('restored_storage', q(
        BEGIN;
        ALTER TABLE durable.edges DISABLE TRIGGER edge_endpoints;
        WITH reserved AS (
            INSERT INTO durable._ids (kind) VALUES ('e') RETURNING id
        )
        INSERT INTO durable.edges (id, source, target, label)
        SELECT id, '1', '99', 'INVALID' FROM reserved;
    ), stderr => \$error),
    0, 'restored graph constraints reject an invalid edge');
like($error, qr/foreign key constraint "edge_target"/,
    'target-node foreign key survives logical restore');
$error = '';
isnt($primary->psql('postgres', 'DROP EXTENSION pg_gql', stderr => \$error),
    0, 'live graph dependencies prevent accidental extension removal');
like($error, qr/other objects depend on it/,
    'extension removal requires an explicit CASCADE');

my $locker = $primary->background_psql('postgres');
$locker->query_safe('BEGIN; LOCK TABLE durable.edges IN ACCESS EXCLUSIVE MODE;');
$error = '';
isnt($primary->psql('postgres',
        "SET statement_timeout = '100ms'; $out_walk", stderr => \$error),
    0, 'graph read is cancellable while acquiring its relation locks');
like($error, qr/canceling statement due to statement timeout/,
    'statement_timeout is surfaced rather than converted to an empty result');
my $gql_read = q(
    SELECT id::bigint FROM gql.query('durable',
        'MATCH ()-[e]->() RETURN GRAPH_ID(e)') AS t(id gql.graphid)
);
$error = '';
isnt($primary->psql('postgres',
        "SET statement_timeout = '100ms'; $gql_read", stderr => \$error),
    0, 'GQL execution is cancellable while acquiring graph locks');
like($error, qr/canceling statement due to statement timeout/,
    'GQL surfaces cancellation rather than returning an empty graph');
$locker->query_safe('ROLLBACK');
$locker->quit;
is($primary->safe_psql('postgres', $out_walk), $before_out,
    'graph access works after cancellation cleanup');
is($primary->safe_psql('postgres', $gql_read), '11',
    'GQL execution works after cancellation cleanup');

$primary->backup('base');
my $copy = PostgreSQL::Test::Cluster->new('storage_copy');
$copy->init_from_backup($primary, 'base');
$copy->adjust_conf('postgresql.conf', 'archive_mode', 'off');
$copy->start;
is($copy->safe_psql('postgres', $out_walk), $before_out,
    'pg_basebackup produces a readable graph copy');
is($copy->safe_psql('postgres', $property_hash), $before_hash,
    'physical backup preserves toasted node properties');
is($copy->safe_psql('postgres', $native_toast), 'true',
    'physical backup preserves native record frames and TOAST ownership');
is($copy->safe_psql('postgres', $incarnations), $before_incarnations,
    'physical backup preserves node and edge incarnations');
$copy->stop;

my $standby = PostgreSQL::Test::Cluster->new('storage_standby');
$standby->init_from_backup($primary, 'base', has_streaming => 1);
$standby->adjust_conf('postgresql.conf', 'archive_mode', 'off');
$standby->start;
$primary->safe_psql('postgres',
    q(SELECT pg_create_restore_point('storage_before_replace')));
my $new_edge = $primary->safe_psql('postgres', q(
    BEGIN;
    DO $$ BEGIN PERFORM gql.delete_edge('durable', '11'); END $$;
    UPDATE durable.nodes SET labels = ARRAY['Durable','Updated'] WHERE id::bigint = 1;
    SELECT gql.create_edge('durable', '1', '2', 'REPLACEMENT');
    COMMIT;
));
$primary->wait_for_replay_catchup($standby);
my $after_out = "0|1|{}\n1|2|{$new_edge}";
my $after_in = "0|2|{}\n1|1|{$new_edge}";
is($standby->safe_psql('postgres', $out_walk), $after_out,
    'streaming standby replays edge deletion and outgoing replacement');
is($standby->safe_psql('postgres', $in_walk), $after_in,
    'incoming adjacency agrees on the hot standby');
is($standby->safe_psql('postgres', $property_hash), $before_hash,
    'standby can read the graph through invoker APIs');
is($standby->safe_psql('postgres', $native_toast), 'true',
    'hot standby reads native frames with replayed TOAST references');
is($standby->safe_psql('postgres', $label_query), '{Durable,Updated}',
    'hot standby reads the replayed update of native node labels');
$primary->safe_psql('postgres', q(
    SELECT gql.compact('durable');
    DELETE FROM directory.edges WHERE id::bigint % 1000000000 = 10;
    SELECT gql.compact('directory');
));
$primary->wait_for_replay_catchup($standby);
is($standby->safe_psql('postgres', $out_walk), $after_out,
    'standby replays replacement chunk publication and delta retirement');
is($standby->safe_psql('postgres', $directory_state), '2|0|256|256',
    'standby replays atomic adjacent-chunk merging in both directions');
is($standby->safe_psql('postgres', $rls_walk), '0|1|{}',
    'hot standby enforces restored row-security policies');
$standby->promote;
cmp_ok($standby->safe_psql('postgres',
        q(SELECT gql.create_node('durable')::bigint)),
    '>', $new_edge, 'promoted standby allocates fresh graph identities');
$standby->stop;

my $segment = $primary->safe_psql('postgres',
    'SELECT pg_walfile_name(pg_current_wal_insert_lsn())');
$primary->safe_psql('postgres', 'SELECT pg_switch_wal()');
$primary->poll_query_until('postgres',
    "SELECT last_archived_wal >= '$segment' FROM pg_stat_archiver")
    or die 'timed out waiting for the restore-point WAL archive';

my $pitr = PostgreSQL::Test::Cluster->new('storage_pitr');
$pitr->init_from_backup($primary, 'base', has_restoring => 1, standby => 0);
$pitr->adjust_conf('postgresql.conf', 'archive_mode', 'off');
$pitr->append_conf('postgresql.conf', q(
recovery_target_name = 'storage_before_replace'
recovery_target_action = 'promote'
));
$pitr->start;
ok($pitr->poll_query_until('postgres', 'SELECT NOT pg_is_in_recovery()'),
    'PITR reaches the named recovery target and promotes');
is($pitr->safe_psql('postgres', $out_walk), $before_out,
    'PITR retains the edge before its later deletion');
is($pitr->safe_psql('postgres', $in_walk), $before_in,
    'PITR restores matching incoming adjacency');
is($pitr->safe_psql('postgres', $property_hash), $before_hash,
    'PITR preserves toasted graph properties');
is($pitr->safe_psql('postgres', $label_query), '{Durable,Source}',
    'PITR preserves node labels from before the later update');
is($pitr->safe_psql('postgres', $rls_walk), '0|1|{}',
    'PITR preserves RLS without traversing private chunks');
$pitr->stop;
$primary->stop;
$primary->append_conf('postgresql.conf', "wal_level = logical\n");
$primary->start;
is($primary->safe_psql('postgres', q(
        SELECT md5(value #>> '{}') FROM gql.query('durable',
            'MATCH (n) WHERE GRAPH_ID(n) = 1 RETURN n.payload') AS t(value jsonb)
    )), $before_hash, 'GQL can read toasted native properties at wal_level logical');
$primary->safe_psql('postgres', q(
    SELECT pg_create_logical_replication_slot('graph_changes', 'test_decoding');
    SELECT gql.create_node('durable', '{"name":"logical"}');
    SELECT gql.set_properties('durable', '1', jsonb_build_object(
        'payload', (SELECT string_agg(md5((i + 1)::text), '')
                    FROM generate_series(1, 3000) AS i)));
    BEGIN;
    SELECT gql.create_node('durable', '{"name":"rolled back"}');
    ROLLBACK;
));
my $logical_id = $primary->safe_psql('postgres', q(
    SELECT id FROM gql.nodes('durable') WHERE properties->>'name' = 'logical'
));
my $logical_hash = $primary->safe_psql('postgres', $property_hash);
isnt($logical_hash, $before_hash, 'native writes succeed at wal_level logical');
my $changes = $primary->safe_psql('postgres', q(
    SELECT string_agg(data, E'\n') FROM pg_logical_slot_get_changes('graph_changes', NULL, NULL)
    WHERE data ~ '^table durable\.nodes'
));
like($changes, qr/^table durable\.nodes: INSERT: id\[gql\.graphid\]:'$logical_id' properties\[jsonb\]:'\{"name": "logical"\}'/m,
    'logical decoding reads native node inserts as heap tuples');
my ($decoded_payload) = $changes =~ /^table durable\.nodes: UPDATE: id\[gql\.graphid\]:'1' properties\[jsonb\]:'[^\n]*"payload": "([0-9a-f]+)"/m;
ok(defined $decoded_payload, 'logical decoding reads toasted native updates');
is($primary->safe_psql('postgres', qq(SELECT md5('$decoded_payload'))), $logical_hash,
    'decoded toasted property matches the stored value');
unlike($changes, qr/rolled back/, 'rolled-back native writes are not decoded');
$primary->safe_psql('postgres', qq(SELECT gql.delete_node('durable', '$logical_id')));
like($primary->safe_psql('postgres', q(
        SELECT string_agg(data, E'\n') FROM pg_logical_slot_get_changes('graph_changes', NULL, NULL)
        WHERE data ~ '^table durable\.nodes'
    )), qr/^table durable\.nodes: DELETE: id\[gql\.graphid\]:'$logical_id'$/m,
    'logical decoding reads native deletes by replica identity');
$primary->safe_psql('postgres', q(
    CREATE TABLE logical_edge (
        id gql.graphid PRIMARY KEY, source gql.graphid NOT NULL,
        target gql.graphid NOT NULL, label text NOT NULL, properties jsonb NOT NULL,
        kind text GENERATED ALWAYS AS ('e'::text) STORED
    ) USING graph_edge_am;
    INSERT INTO logical_edge (id, source, target, label, properties) VALUES ('1', '2', '3', 'KNOWS', '{}');
));
$error = '';
isnt($primary->psql('postgres', q(UPDATE logical_edge SET label = ''), stderr => \$error), 0,
    'logically logged edges reject labels a rewrite could not encode');
like($error, qr/edge record label must not be empty/, 'empty edge label error is explicit');
$primary->safe_psql('postgres', q(VACUUM FULL logical_edge; CLUSTER logical_edge USING logical_edge_pkey));
is($primary->safe_psql('postgres', q(SELECT label FROM logical_edge; DROP TABLE logical_edge)), 'KNOWS',
    'rewrites encode logically logged edges');
$primary->safe_psql('postgres', q(
    SELECT gql.create_node('durable', '{"name":"heap layout"}');
    SELECT pg_drop_replication_slot('graph_changes');
));
$primary->stop('immediate');
$primary->start;
is($primary->safe_psql('postgres', $property_hash), $logical_hash,
    'rows written at wal_level logical survive crash recovery');
$primary->stop;
$primary->adjust_conf('postgresql.conf', 'wal_level', 'replica');
$primary->start;
is($primary->safe_psql('postgres', q(
        SELECT count(*) FROM gql.nodes('durable') WHERE properties->>'name' = 'heap layout'
    )), '1', 'rows written at wal_level logical stay readable at replica');
$primary->safe_psql('postgres', q(
    SELECT gql.set_properties('durable', id, '{"name":"native again"}')
    FROM gql.nodes('durable') WHERE properties->>'name' = 'heap layout';
));
is($primary->safe_psql('postgres', q(
        SELECT count(*) FROM gql.nodes('durable') WHERE properties->>'name' = 'native again'
    )), '1', 'heap-layout rows can be updated back to the native layout');
is($primary->safe_psql('postgres', $property_hash), $logical_hash,
    'mixed tuple layouts keep toasted properties readable');
$primary->stop;
done_testing();
