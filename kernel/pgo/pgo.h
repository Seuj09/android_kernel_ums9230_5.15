/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Clang PGO (Profile-Guided Optimization) kernel runtime for Linux 5.15 + LLVM 14.
 * Matches LLVM release/14.x InstrProfData.inc (INSTR_PROF_RAW_VERSION = 8).
 */
#ifndef _PGO_H
#define _PGO_H

#include <linux/types.h>

/* LLVM raw profile magic for 64-bit little-endian targets */
#define LLVM_INSTR_PROF_RAW_MAGIC_64 \
	((u64)255 << 56 | (u64)'l' << 48 | (u64)'p' << 40 | (u64)'r' << 32 | \
	 (u64)'o' << 24 | (u64)'f' << 16 | (u64)'r' << 8 | (u64)129)

#define LLVM_VARIANT_MASK_IR_PROF	(0x1ULL << 56)

#if CONFIG_CLANG_VERSION >= 140000
#define LLVM_INSTR_PROF_RAW_VERSION	8
#elif CONFIG_CLANG_VERSION >= 130000
#define LLVM_INSTR_PROF_RAW_VERSION	7
#else
#define LLVM_INSTR_PROF_RAW_VERSION	5
#endif

#define LLVM_INSTR_PROF_RAW_VERSION_VAR	__llvm_profile_raw_version
#define LLVM_INSTR_PROF_DATA_ALIGNMENT	8
#define LLVM_INSTR_PROF_IPVK_FIRST	0
#define LLVM_INSTR_PROF_IPVK_LAST	1
#define LLVM_INSTR_PROF_MAX_NUM_VAL_PER_SITE 255

/**
 * struct llvm_prf_header - LLVM 14 (raw v8) profile file header.
 * Field order matches llvm/include/llvm/ProfileData/InstrProfData.inc.
 */
struct llvm_prf_header {
	u64 magic;
	u64 version;
#if LLVM_INSTR_PROF_RAW_VERSION >= 7
	u64 binary_ids_size;
#endif
	u64 data_size;
#if LLVM_INSTR_PROF_RAW_VERSION >= 8
	u64 padding_bytes_before_counters;
#endif
	u64 counters_size;
#if LLVM_INSTR_PROF_RAW_VERSION >= 8
	u64 padding_bytes_after_counters;
#endif
	u64 names_size;
	u64 counters_delta;
	u64 names_delta;
	u64 value_kind_last;
};

/**
 * struct llvm_prf_data - per-function profile metadata emitted by Clang.
 */
struct llvm_prf_data {
	const u64 name_ref;
	const u64 func_hash;
	const void *counter_ptr;
	const void *function_ptr;
	void *values;
	const u32 num_counters;
	const u16 num_value_sites[LLVM_INSTR_PROF_IPVK_LAST + 1];
} __aligned(LLVM_INSTR_PROF_DATA_ALIGNMENT);

/**
 * struct llvm_prf_value_node - linked-list node for indirect-call / memop value profiling.
 */
struct llvm_prf_value_node {
	u64 value;
	u64 count;
	struct llvm_prf_value_node *next;
};

struct llvm_prf_value_data {
	u64 value;
	u64 count;
};

struct llvm_prf_value_record {
	u32 kind;
	u32 num_value_sites;
	u8 site_count_array[];
};

struct llvm_prf_value_node_data {
	u32 total_size;
	u32 num_value_kinds;
};

extern u64 __llvm_profile_raw_version;

extern struct llvm_prf_data __llvm_prf_data_start[];
extern struct llvm_prf_data __llvm_prf_data_end[];

extern u64 __llvm_prf_cnts_start[];
extern u64 __llvm_prf_cnts_end[];

extern char __llvm_prf_names_start[];
extern char __llvm_prf_names_end[];

extern struct llvm_prf_value_node __llvm_prf_vnds_start[];
extern struct llvm_prf_value_node __llvm_prf_vnds_end[];

unsigned long prf_lock(void);
void prf_unlock(unsigned long flags);
void prf_reset_nodes(void);

#define __DEFINE_PRF_SIZE(s) \
	static inline unsigned long prf_ ## s ## _size(void)		\
	{								\
		unsigned long start = (unsigned long)__llvm_prf_ ## s ## _start; \
		unsigned long end = (unsigned long)__llvm_prf_ ## s ## _end; \
		return roundup(end - start, sizeof(__llvm_prf_ ## s ## _start[0])); \
	}								\
	static inline unsigned long prf_ ## s ## _count(void)		\
	{								\
		return prf_ ## s ## _size() / sizeof(__llvm_prf_ ## s ## _start[0]); \
	}

__DEFINE_PRF_SIZE(data);
__DEFINE_PRF_SIZE(cnts);
__DEFINE_PRF_SIZE(names);
__DEFINE_PRF_SIZE(vnds);

#undef __DEFINE_PRF_SIZE

static inline u8 prf_get_padding(u64 size)
{
	return 7 & (sizeof(u64) - size % sizeof(u64));
}

#endif /* _PGO_H */
