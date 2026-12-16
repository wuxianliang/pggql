/* SPDX-License-Identifier: MIT */

#include "postgres.h"

#include "access/heaptoast.h"
#include "access/valid.h"
#include "access/xlog.h"
#include "catalog/namespace.h"
#include "catalog/pg_type.h"
#include "commands/defrem.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"

#include "native.h"
#include "../record.h"

uint8
gql_native_check_desc(TupleDesc desc)
{
	static const char *const node_names[] = {"id", "properties", "labels", "kind", "_incarnation"};
	static const char *const edge_names[] = {"id", "source", "target", "label", "properties", "kind", "directed", "_incarnation"};
	static const Oid node_types[] = {InvalidOid, JSONBOID, TEXTARRAYOID, TEXTOID, UUIDOID};
	static const Oid edge_types[] = {InvalidOid, InvalidOid, InvalidOid, TEXTOID, JSONBOID, TEXTOID, BOOLOID, UUIDOID};
	bool		has_incarnation = desc->natts == lengthof(node_names) ||
		desc->natts == lengthof(edge_names);
	bool		has_direction = desc->natts >= lengthof(edge_names) - 1;
	bool		edge = desc->natts >= lengthof(edge_names) - 2;
	const char *const *names = edge ? edge_names : node_names;
	const Oid  *types = edge ? edge_types : node_types;
	Oid			id_type;
	Oid			property_type = JSONBOID;
	int			i;

	if (desc->natts < lengthof(node_names) - 1 || desc->natts > lengthof(edge_names))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("unsupported pggql native row layout")));
	id_type = TupleDescAttr(desc, 0)->atttypid;
	if (TupleDescAttr(desc, edge ? 4 : 1)->atttypid != JSONBOID)
		property_type = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
									   CStringGetDatum("property_map"),
									   ObjectIdGetDatum(get_namespace_oid("gql", false)));
	for (i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute attr = TupleDescAttr(desc, i);
		Oid			type = types[i] == JSONBOID ? property_type :
			OidIsValid(types[i]) ? types[i] : id_type;

		if (attr->attisdropped || attr->atttypid != type ||
			(type == id_type && (attr->attlen != sizeof(int64) || !attr->attbyval)) ||
			strcmp(NameStr(attr->attname), names[i]) != 0)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("unsupported pggql native column \"%s\"", NameStr(attr->attname)),
					 errdetail("Native graph access methods require the fixed node or edge row layout.")));
	}
	if (property_type != JSONBOID)
	{
		if (has_incarnation)
			return edge ? GQL_EDGE_RECORD_V5 : GQL_NODE_RECORD_V5;
		if (has_direction)
			return GQL_EDGE_RECORD_V4;
		return edge ? GQL_EDGE_RECORD_V3 : GQL_NODE_RECORD_V4;
	}
	if (has_direction || has_incarnation)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("edge orientation and element incarnation require native typed graph properties")));
	return edge ? GQL_EDGE_RECORD_V2 : GQL_NODE_RECORD_V3;
}

void
gql_native_check_relation(Relation relation)
{
	uint8		kind = gql_native_check_desc(RelationGetDescr(relation));
	char	   *am = get_am_name(relation->rd_rel->relam);
	const char *expected = gql_edge_record_kind(kind) ? "graph_edge_am" : "graph_node_am";
	Oid			graphid = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
										CStringGetDatum("graphid"),
										ObjectIdGetDatum(get_namespace_oid("gql", false)));

	if (am == NULL || strcmp(am, expected) != 0 ||
		TupleDescAttr(RelationGetDescr(relation), 0)->atttypid != graphid)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("pggql native row layout does not match its access method")));
	pfree(am);
}

void
gql_native_check_write(Relation relation)
{
	gql_native_check_relation(relation);
}

/* Checks the constraints that every stored graph row must satisfy. */
static uint8
validate_logical(HeapTuple tuple, TupleDesc desc, Datum *values, bool *nulls)
{
	uint8		kind = gql_native_check_desc(desc);
	bool		edge = gql_edge_record_kind(kind);
	text	   *kind_value;

	if (tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE)
		elog(ERROR, "cannot encode an already-native graph tuple");
	heap_deform_tuple(tuple, desc, values, nulls);
	for (int i = 0; i < desc->natts; i++)
		if (nulls[i])
			ereport(ERROR,
					(errcode(ERRCODE_NOT_NULL_VIOLATION),
					 errmsg("native graph column \"%s\" must not be null",
							NameStr(TupleDescAttr(desc, i)->attname))));
	kind_value = (text *) DatumGetPointer(values[edge ? 5 : 3]);
	if (VARATT_IS_EXTERNAL(kind_value) || VARATT_IS_COMPRESSED(kind_value) ||
		VARSIZE_ANY_EXHDR(kind_value) != 1 ||
		*VARDATA_ANY(kind_value) != (edge ? 'e' : 'n'))
		ereport(ERROR,
				(errcode(ERRCODE_CHECK_VIOLATION),
				 errmsg("native graph entity kind does not match its access method")));
	/* Rewrites encode every row, so logical-layout rows must stay encodable. */
	if (edge)
	{
		struct varlena *label = (struct varlena *) DatumGetPointer(values[3]);

		if (!VARATT_IS_EXTERNAL(label) && !VARATT_IS_COMPRESSED(label) &&
			VARSIZE_ANY_EXHDR(label) == 0)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("edge record label must not be empty")));
	}
	return kind;
}

/*
 * Returns the tuple to place on the page. Logical decoding reads WAL tuple
 * data with the relation's descriptor, so a logically logged relation stores
 * the standard heap layout; otherwise the compact native body is stored.
 * Readers accept both layouts, which may coexist after wal_level changes.
 */
HeapTuple
gql_native_form(Relation relation, HeapTuple tuple)
{
	Datum		values[8];
	bool		nulls[lengthof(values)];
	HeapTuple	result;

	if (!RelationIsLogicallyLogged(relation))
		return gql_native_encode(tuple, RelationGetDescr(relation));
	validate_logical(tuple, RelationGetDescr(relation), values, nulls);
	result = heap_copytuple(tuple);
	result->t_data->t_infomask2 &= ~GQL_NATIVE_TUPLE;
	return result;
}

HeapTuple
gql_native_encode(HeapTuple tuple, TupleDesc desc)
{
	Datum		values[8];
	bool		nulls[lengthof(values)];
	uint8		kind = validate_logical(tuple, desc, values, nulls);
	bool		edge = gql_edge_record_kind(kind);
	int			label_index = edge ? 3 : 2;
	int			property_index = edge ? 4 : 1;
	bytea	   *body;
	Size		body_size;
	Size		header = MAXALIGN(SizeofHeapTupleHeader);
	HeapTuple	result;
	body = gql_pack_storage_record(kind, DatumGetInt64(values[0]),
								   edge ? DatumGetInt64(values[1]) : 0,
								   edge ? DatumGetInt64(values[2]) : 0,
								   !gql_directed_record_layout(kind) || DatumGetBool(values[6]),
								   gql_incarnation_record_layout(kind) ?
								   DatumGetUUIDP(values[desc->natts - 1]) : NULL,
								   (struct varlena *) DatumGetPointer(values[label_index]),
								   (struct varlena *) DatumGetPointer(values[property_index]));
	body_size = VARSIZE(body) - VARHDRSZ;
	result = palloc0(HEAPTUPLESIZE + header + body_size);
	result->t_len = header + body_size;
	result->t_self = tuple->t_self;
	result->t_tableOid = tuple->t_tableOid;
	result->t_data = (HeapTupleHeader) ((char *) result + HEAPTUPLESIZE);
	memcpy(result->t_data, tuple->t_data, SizeofHeapTupleHeader);
	result->t_data->t_hoff = header;
	result->t_data->t_infomask &= ~(HEAP_HASNULL | HEAP_HASEXTERNAL);
	result->t_data->t_infomask |= HEAP_HASVARWIDTH;
	if (VARATT_IS_EXTERNAL(DatumGetPointer(values[property_index])) ||
		VARATT_IS_EXTERNAL(DatumGetPointer(values[label_index])))
		result->t_data->t_infomask |= HEAP_HASEXTERNAL;
	result->t_data->t_infomask2 |= GQL_NATIVE_TUPLE;
	HeapTupleHeaderSetNatts(result->t_data, desc->natts);
	memcpy((char *) result->t_data + header, VARDATA(body), body_size);
	pfree(body);
	if (result->t_len > tuple->t_len)
		elog(ERROR, "native graph tuple exceeds its logical representation");
	return result;
}

static Datum
deform_datum(const GqlRecordBytes *value, MemoryContext owner, int index, uint8 *allocated)
{
	void	   *copy;

	/* Inline short varlenas can be used unaligned, as in a heap slot. */
	if (VARATT_IS_SHORT(value->datum) && !VARATT_IS_EXTERNAL(value->datum))
		return PointerGetDatum(value->datum);
	copy = MemoryContextAlloc(owner, value->datum_size);
	memcpy(copy, value->datum, value->datum_size);
	*allocated |= 1U << index;
	return PointerGetDatum(copy);
}

uint8
gql_native_deform(HeapTuple tuple, TupleDesc desc, uint8 kind, Datum *values, bool *nulls,
				  int first, int natts, MemoryContext owner)
{
	bool		edge = gql_edge_record_kind(kind);
	int			kind_index = edge ? 5 : 3;
	int			label_index = edge ? 3 : 2;
	int			property_index = edge ? 4 : 1;
	GqlRecordView view;
	Size		header = tuple->t_data->t_hoff;
	uint8		allocated = 0;

	Assert(first >= 0 && first <= natts && natts <= desc->natts);
	if (!(tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE) ||
		header != MAXALIGN(SizeofHeapTupleHeader) || header > tuple->t_len ||
		!gql_storage_record_view((char *) tuple->t_data + header,
								 tuple->t_len - header, &view) || view.kind != kind)
		ereport(ERROR,
				(errcode(ERRCODE_DATA_CORRUPTED),
				 errmsg("invalid pggql native tuple"),
				 errhint("Recreate any development database using an older storage format.")));
	for (int i = first; i < natts; i++)
	{
		nulls[i] = false;
		if (i == 0)
			values[i] = Int64GetDatum(view.id);
		else if (i == label_index)
			values[i] = deform_datum(edge ? &view.label : &view.labels, owner, i, &allocated);
		else if (i == property_index)
			values[i] = deform_datum(&view.properties, owner, i, &allocated);
		else if (gql_directed_record_layout(kind) && i == 6)
			values[i] = BoolGetDatum(view.directed);
		else if (i == kind_index)
		{
			MemoryContext old = MemoryContextSwitchTo(owner);

			values[i] = PointerGetDatum(cstring_to_text(edge ? "e" : "n"));
			MemoryContextSwitchTo(old);
			allocated |= 1U << i;
		}
		else if (view.incarnation != NULL && i == desc->natts - 1)
		{
			pg_uuid_t  *incarnation = MemoryContextAlloc(owner, sizeof(*incarnation));

			memcpy(incarnation->data, view.incarnation, UUID_LEN);
			values[i] = UUIDPGetDatum(incarnation);
			allocated |= 1U << i;
		}
		else
		{
			Assert(edge && (i == 1 || i == 2));
			values[i] = Int64GetDatum(i == 1 ? view.source : view.target);
		}
	}
	return allocated;
}

HeapTuple
gql_native_decode(HeapTuple tuple, TupleDesc desc)
{
	Datum		values[8];
	bool		nulls[lengthof(values)];
	HeapTuple	result;
	uint16		data_flags;
	Size		header;
	uint8		allocated;

	if (!(tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE))
		return heap_copytuple(tuple);
	allocated = gql_native_deform(tuple, desc, gql_native_check_desc(desc),
								  values, nulls, 0, desc->natts, CurrentMemoryContext);
	result = heap_form_tuple(desc, values, nulls);
	for (int i = 0; i < desc->natts; i++)
		if (allocated & (1U << i))
			pfree(DatumGetPointer(values[i]));

	/* Preserve transaction/system attributes, but use the logical data layout. */
	data_flags = result->t_data->t_infomask & (HEAP_HASNULL | HEAP_HASVARWIDTH | HEAP_HASEXTERNAL);
	header = result->t_data->t_hoff;
	memcpy(result->t_data, tuple->t_data, SizeofHeapTupleHeader);
	result->t_data->t_hoff = header;
	result->t_data->t_infomask &= ~(HEAP_HASNULL | HEAP_HASVARWIDTH | HEAP_HASEXTERNAL);
	result->t_data->t_infomask |= data_flags;
	result->t_data->t_infomask2 &= ~GQL_NATIVE_TUPLE;
	result->t_self = tuple->t_self;
	result->t_tableOid = tuple->t_tableOid;
	return result;
}

HeapTuple
gql_native_toast(Relation relation, HeapTuple tuple, HeapTuple oldtuple, int options)
{
	HeapTuple	oldplain = oldtuple == NULL ? NULL :
		gql_native_decode(oldtuple, RelationGetDescr(relation));
	HeapTuple	result = heap_toast_insert_or_update(relation, tuple, oldplain, options);

	if (oldplain != NULL)
		heap_freetuple(oldplain);
	return result;
}

void
gql_native_toast_delete(Relation relation, HeapTuple tuple, bool speculative)
{
	HeapTuple	plain = gql_native_decode(tuple, RelationGetDescr(relation));

	heap_toast_delete(relation, plain, speculative);
	heap_freetuple(plain);
}

bool
gql_native_key_test(HeapTuple tuple, TupleDesc desc, int nkeys, ScanKey keys)
{
	HeapTuple	plain;
	bool		matches;

	if (nkeys == 0)
		return true;
	plain = gql_native_decode(tuple, desc);
	matches = HeapKeyTest(plain, desc, nkeys, keys);
	heap_freetuple(plain);
	return matches;
}
