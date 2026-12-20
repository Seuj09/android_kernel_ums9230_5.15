// SPDX-License-Identifier: GPL-2.0
/*
 * Clang PGO runtime instrumentation hooks for the Linux kernel.
 */
#define pr_fmt(fmt) "pgo: " fmt

#include <linux/bitops.h>
#include <linux/kernel.h>
#include <linux/export.h>
#include <linux/spinlock.h>
#include <linux/types.h>
#include "pgo.h"

/*
 * This lock guards both profile counter serialization and value-profile
 * node allocation in IRQ / atomic contexts.
 */
static DEFINE_SPINLOCK(pgo_lock);
static int current_node;

unsigned long prf_lock(void)
{
	unsigned long flags;

	spin_lock_irqsave(&pgo_lock, flags);
	return flags;
}

void prf_unlock(unsigned long flags)
{
	spin_unlock_irqrestore(&pgo_lock, flags);
}

void prf_reset_nodes(void)
{
	current_node = 0;
}

/*
 * Allocate a value-profile node from the linker-reserved __llvm_prf_vnds pool.
 * Must be called with prf_lock() held.
 */
static struct llvm_prf_value_node *allocate_node(struct llvm_prf_data *p,
						 u32 index, u64 value)
{
	const int max_vnds = prf_vnds_count();

	if (WARN_ON_ONCE(current_node >= max_vnds))
		return NULL;

	return &__llvm_prf_vnds_start[current_node++];
}

static void instrument_values(u64 target_value, void *data, u32 index)
{
	struct llvm_prf_data *p = (struct llvm_prf_data *)data;
	struct llvm_prf_value_node **counters;
	struct llvm_prf_value_node *curr;
	struct llvm_prf_value_node *min = NULL;
	struct llvm_prf_value_node *prev = NULL;
	u64 min_count = U64_MAX;
	u8 values = 0;
	unsigned long flags;

	if (!p || !p->values)
		return;

	flags = prf_lock();

	counters = (struct llvm_prf_value_node **)p->values;
	curr = counters[index];

	while (curr) {
		if (target_value == curr->value) {
			curr->count++;
			goto out;
		}

		if (curr->count < min_count) {
			min_count = curr->count;
			min = curr;
		}

		prev = curr;
		curr = curr->next;
		values++;
	}

	if (values >= LLVM_INSTR_PROF_MAX_NUM_VAL_PER_SITE) {
		if (!min->count || !(--min->count)) {
			curr = min;
			curr->value = target_value;
			curr->count++;
		}
		goto out;
	}

	curr = allocate_node(p, index, target_value);
	if (!curr)
		goto out;

	curr->value = target_value;
	curr->count = 1;

	if (!counters[index])
		counters[index] = curr;
	else if (prev && !prev->next)
		prev->next = curr;

out:
	prf_unlock(flags);
}

void __llvm_profile_instrument_target(u64 target_value, void *data, u32 index);
void __llvm_profile_instrument_target(u64 target_value, void *data, u32 index)
{
	instrument_values(target_value, data, index);
}
EXPORT_SYMBOL(__llvm_profile_instrument_target);

void __llvm_profile_instrument_memop(u64 target_value, void *data,
				     u32 counter_index);
void __llvm_profile_instrument_memop(u64 target_value, void *data,
				     u32 counter_index)
{
	u64 rep_value;

	if (target_value <= 8) {
		rep_value = target_value;
	} else {
		unsigned int msb = fls64(target_value) - 1;

		rep_value = 1ULL << msb;
	}
	instrument_values(rep_value, data, counter_index);
}
EXPORT_SYMBOL(__llvm_profile_instrument_memop);

/* Referenced by Clang -fprofile-generate objects to force runtime linkage. */
int __llvm_profile_runtime;
EXPORT_SYMBOL(__llvm_profile_runtime);
