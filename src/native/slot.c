/* SPDX-License-Identifier: MIT */

#include "postgres.h"

#include "access/xact.h"
#include "storage/bufmgr.h"
#include "utils/memutils.h"

#include "native.h"

typedef struct GqlTupleSlot
{
	BufferHeapTupleTableSlot base;
	HeapTuple	logical;
	int			ncopies;
	uint8		kind;
	void	   *copies[4];
} GqlTupleSlot;

static void
slot_init(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	gslot->base.buffer = InvalidBuffer;
	gslot->base.base.tuple = NULL;
	gslot->base.base.off = 0;
	gslot->logical = NULL;
	gslot->ncopies = 0;
	gslot->kind = 0;
}

static void
slot_reset_attrs(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	while (gslot->ncopies > 0)
		pfree(gslot->copies[--gslot->ncopies]);
	slot->tts_nvalid = 0;
}

static void
slot_clear(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	if (gslot->logical != NULL)
		heap_freetuple(gslot->logical);
	if (TTS_SHOULDFREE(slot))
		heap_freetuple(gslot->base.base.tuple);
	if (BufferIsValid(gslot->base.buffer))
		ReleaseBuffer(gslot->base.buffer);
	gslot->logical = NULL;
	gslot->base.base.tuple = NULL;
	gslot->base.buffer = InvalidBuffer;
	gslot->base.base.off = 0;
	slot_reset_attrs(slot);
	slot->tts_flags &= ~TTS_FLAG_SHOULDFREE;
	slot->tts_flags |= TTS_FLAG_EMPTY;
	ItemPointerSetInvalid(&slot->tts_tid);
}

static void
slot_materialize(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;
	MemoryContext old;

	if (TTS_SHOULDFREE(slot))
		return;
	old = MemoryContextSwitchTo(slot->tts_mcxt);
	if (gslot->base.base.tuple == NULL)
		gslot->base.base.tuple = heap_form_tuple(slot->tts_tupleDescriptor,
											   slot->tts_values, slot->tts_isnull);
	else
		gslot->base.base.tuple = heap_copytuple(gslot->base.base.tuple);
	MemoryContextSwitchTo(old);
	slot_reset_attrs(slot);
	slot->tts_flags |= TTS_FLAG_SHOULDFREE;
	if (BufferIsValid(gslot->base.buffer))
	{
		ReleaseBuffer(gslot->base.buffer);
		gslot->base.buffer = InvalidBuffer;
	}
}

static HeapTuple
slot_heap_tuple(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	if (gslot->base.base.tuple == NULL)
		slot_materialize(slot);
	if (!(gslot->base.base.tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE))
		return gslot->base.base.tuple;
	if (gslot->logical == NULL)
	{
		MemoryContext old = MemoryContextSwitchTo(slot->tts_mcxt);

		gslot->logical = gql_native_decode(gslot->base.base.tuple, slot->tts_tupleDescriptor);
		MemoryContextSwitchTo(old);
	}
	return gslot->logical;
}

static void
slot_get_attrs(TupleTableSlot *slot, int natts)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;
	TupleDesc	desc = slot->tts_tupleDescriptor;
	HeapTuple	tuple = gslot->base.base.tuple;

	if (gslot->logical == NULL && tuple != NULL &&
		(tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE))
	{
		int			first = slot->tts_nvalid;
		uint8		kind = gslot->kind;
		uint8		allocated;

		if (kind == 0)
		{
			kind = gql_native_check_desc(desc);
			if (TTS_FIXED(slot))
				gslot->kind = kind;
		}
		/* SQL attribute access need not build a logical heap tuple. */
		allocated = gql_native_deform(tuple, desc, kind, slot->tts_values, slot->tts_isnull,
									  first, natts, slot->tts_mcxt);
		for (int i = first; i < natts; i++)
			if (allocated & (1U << i))
			{
				Assert(gslot->ncopies < lengthof(gslot->copies));
				gslot->copies[gslot->ncopies++] = DatumGetPointer(slot->tts_values[i]);
			}
		slot->tts_nvalid = natts;
	}
	else
	{
		heap_deform_tuple(slot_heap_tuple(slot), desc, slot->tts_values, slot->tts_isnull);
		slot->tts_nvalid = desc->natts;
	}
}

static Datum
slot_get_sysattr(TupleTableSlot *slot, int attnum, bool *isnull)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	if (gslot->base.base.tuple == NULL)
		slot_materialize(slot);
	return heap_getsysattr(gslot->base.base.tuple, attnum,
						   slot->tts_tupleDescriptor, isnull);
}

static bool
slot_current_xact(TupleTableSlot *slot)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;

	if (gslot->base.base.tuple == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("virtual graph tuple has no inserting transaction")));
	return TransactionIdIsCurrentTransactionId(
		HeapTupleHeaderGetXmin(gslot->base.base.tuple->t_data));
}

static HeapTuple
slot_copy_heap(TupleTableSlot *slot)
{
	return heap_copytuple(slot_heap_tuple(slot));
}

static MinimalTuple
slot_copy_minimal(TupleTableSlot *slot, Size extra)
{
	return minimal_tuple_from_heap_tuple(slot_heap_tuple(slot), extra);
}

static void
slot_copy(TupleTableSlot *dst, TupleTableSlot *src)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) dst;
	MemoryContext old;

	slot_clear(dst);
	old = MemoryContextSwitchTo(dst->tts_mcxt);
	gslot->base.base.tuple = ExecCopySlotHeapTuple(src);
	MemoryContextSwitchTo(old);
	dst->tts_flags &= ~TTS_FLAG_EMPTY;
	dst->tts_flags |= TTS_FLAG_SHOULDFREE;
	dst->tts_tid = src->tts_tid;
	dst->tts_tableOid = src->tts_tableOid;
}

const TupleTableSlotOps GqlTTSOps = {
	.base_slot_size = sizeof(GqlTupleSlot),
	.init = slot_init,
	.release = slot_clear,
	.clear = slot_clear,
	.getsomeattrs = slot_get_attrs,
	.getsysattr = slot_get_sysattr,
	.is_current_xact_tuple = slot_current_xact,
	.materialize = slot_materialize,
	.copyslot = slot_copy,
	.get_heap_tuple = slot_heap_tuple,
	.get_minimal_tuple = NULL,
	.copy_heap_tuple = slot_copy_heap,
	.copy_minimal_tuple = slot_copy_minimal
};

void
gql_native_slot_written(TupleTableSlot *slot, HeapTuple tuple)
{
	GqlTupleSlot *gslot;

	if (slot->tts_ops != &GqlTTSOps)
		return;
	gslot = (GqlTupleSlot *) slot;
	if (gslot->logical != tuple)
		return;
	if (TTS_SHOULDFREE(slot))
		heap_freetuple(gslot->base.base.tuple);
	if (BufferIsValid(gslot->base.buffer))
	{
		ReleaseBuffer(gslot->base.buffer);
		gslot->base.buffer = InvalidBuffer;
	}
	gslot->base.base.tuple = tuple;
	gslot->logical = NULL;
	slot_reset_attrs(slot);
	slot->tts_flags |= TTS_FLAG_SHOULDFREE;
}

static TupleTableSlot *
store_tuple(HeapTuple tuple, TupleTableSlot *slot, Buffer buffer, bool transfer)
{
	GqlTupleSlot *gslot = (GqlTupleSlot *) slot;
	HeapTupleData saved = *tuple;

	Assert(slot->tts_ops == &GqlTTSOps);
	/* Rows written while logically logged keep the standard heap layout. */
	if (!(tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE) &&
		HeapTupleHeaderGetNatts(tuple->t_data) != slot->tts_tupleDescriptor->natts)
		ereport(ERROR,
				(errcode(ERRCODE_DATA_CORRUPTED),
				 errmsg("graph access method encountered an invalid tuple")));
	/* Input may be the slot's own workspace, which clearing must not destroy. */
	if (gslot->logical != NULL)
	{
		heap_freetuple(gslot->logical);
		gslot->logical = NULL;
	}
	if (TTS_SHOULDFREE(slot))
	{
		heap_freetuple(gslot->base.base.tuple);
		slot->tts_flags &= ~TTS_FLAG_SHOULDFREE;
	}
	slot_reset_attrs(slot);
	if (gslot->base.buffer != buffer)
	{
		if (BufferIsValid(gslot->base.buffer))
			ReleaseBuffer(gslot->base.buffer);
		gslot->base.buffer = buffer;
		if (BufferIsValid(buffer) && !transfer)
			IncrBufferRefCount(buffer);
	}
	else if (transfer && BufferIsValid(buffer))
		ReleaseBuffer(buffer);
	gslot->base.base.tupdata = saved;
	gslot->base.base.tuple = &gslot->base.base.tupdata;
	gslot->base.base.off = 0;
	slot->tts_flags &= ~TTS_FLAG_EMPTY;
	slot->tts_tid = saved.t_self;
	slot->tts_tableOid = saved.t_tableOid;
	return slot;
}

bool
gql_native_slot_record_view(TupleTableSlot *slot, GqlRecordView *view)
{
	GqlTupleSlot *gslot;
	HeapTuple	tuple;
	Size		header;

	if (slot->tts_ops != &GqlTTSOps)
		return false;
	gslot = (GqlTupleSlot *) slot;
	tuple = gslot->base.base.tuple;
	if (gslot->logical != NULL || tuple == NULL ||
		!(tuple->t_data->t_infomask2 & GQL_NATIVE_TUPLE))
		return false;
	header = tuple->t_data->t_hoff;
	if (header != MAXALIGN(SizeofHeapTupleHeader) || header > tuple->t_len)
		return false;
	return gql_storage_record_view((char *) tuple->t_data + header,
								   tuple->t_len - header, view);
}

TupleTableSlot *
gql_StoreBufferHeapTuple(HeapTuple tuple, TupleTableSlot *slot, Buffer buffer)
{
	return store_tuple(tuple, slot, buffer, false);
}

TupleTableSlot *
gql_StorePinnedBufferHeapTuple(HeapTuple tuple, TupleTableSlot *slot, Buffer buffer)
{
	return store_tuple(tuple, slot, buffer, true);
}

TupleTableSlot *
gql_StoreHeapTuple(HeapTuple tuple, TupleTableSlot *slot, bool should_free)
{
	if (slot->tts_ops == &GqlTTSOps)
	{
		if (should_free)
			elog(ERROR, "native scan cannot transfer an unbuffered tuple");
		return store_tuple(tuple, slot, InvalidBuffer, false);
	}
	else
	{
		HeapTuple	plain = gql_native_decode(tuple, slot->tts_tupleDescriptor);

		if (should_free)
			heap_freetuple(tuple);
		return ExecStoreHeapTuple(plain, slot, true);
	}
}
