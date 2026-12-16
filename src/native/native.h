/* SPDX-License-Identifier: MIT */

#ifndef PG_GQL_NATIVE_H
#define PG_GQL_NATIVE_H

#include "access/heapam.h"
#include "access/tableam.h"
#include "executor/tuptable.h"
#include "utils/relcache.h"

#include "../record.h"

#if (PG_VERSION_NUM < 180007 || PG_VERSION_NUM >= 200000)
#error "pggql native storage requires PostgreSQL 18 (18.7+) or 19"
#endif

#define GQL_NATIVE_TUPLE 0x0800

StaticAssertDecl((GQL_NATIVE_TUPLE & (HEAP_NATTS_MASK | HEAP2_XACT_MASK)) == 0,
				 "native flag must not overlap PostgreSQL 18 tuple flags");

#ifndef PG_GQL_NATIVE_RENAMES_H
extern const TupleTableSlotOps GqlTTSOps;
extern const TableAmRoutine *gql_GetHeapamTableAmRoutine(void);
extern HeapTuple gql_heap_getnext(TableScanDesc sscan, ScanDirection direction);
extern TupleTableSlot *gql_StoreBufferHeapTuple(HeapTuple tuple,
												TupleTableSlot *slot, Buffer buffer);
extern TupleTableSlot *gql_StorePinnedBufferHeapTuple(HeapTuple tuple,
													  TupleTableSlot *slot, Buffer buffer);
extern TupleTableSlot *gql_StoreHeapTuple(HeapTuple tuple, TupleTableSlot *slot,
										  bool should_free);
#endif
extern uint8 gql_native_check_desc(TupleDesc desc);
extern void gql_native_check_relation(Relation relation);
extern void gql_native_check_write(Relation relation);
extern HeapTuple gql_native_encode(HeapTuple tuple, TupleDesc desc);
extern HeapTuple gql_native_form(Relation relation, HeapTuple tuple);
/* Returns the attribute mask of owned copies; packed datums borrow the tuple. */
extern uint8 gql_native_deform(HeapTuple tuple, TupleDesc desc, uint8 kind,
							   Datum *values, bool *nulls, int first, int natts,
							   MemoryContext owner);
/* Returns a standard heap copy; a tuple already in that layout is copied. */
extern HeapTuple gql_native_decode(HeapTuple tuple, TupleDesc desc);
extern HeapTuple gql_native_toast(Relation relation, HeapTuple tuple,
								  HeapTuple oldtuple, int options);
extern void gql_native_toast_delete(Relation relation, HeapTuple tuple,
									bool speculative);
extern void gql_native_slot_written(TupleTableSlot *slot, HeapTuple tuple);
extern bool gql_native_key_test(HeapTuple tuple, TupleDesc desc, int nkeys,
								ScanKey keys);
extern bool gql_native_slot_record_view(TupleTableSlot *slot, GqlRecordView *view);

#endif
