/* SPDX-License-Identifier: GPL-2.0 */
/*
 * MemPulse (v2.0.0): RAM-tiered MGLRU working-set touch reclaim shield,
 * 3/4/8 GB swappiness bias (wired to both MGLRU and classic LRU), 100%
 * lock-free TGID foreground-chain OOM protection, CompactGuard (interaction-
 * and thermal-gated proactive compaction), SwapFlow (task-aware ZRAM swap-in
 * readahead), and SlabShield (multitasking VFS dentry/inode cache preservation).
 */
#define pr_fmt(fmt) "mempulse: " fmt

#include <linux/module.h>
#include <linux/mm.h>
#include <linux/swap.h>
#include <linux/atomic.h>
#include <linux/sysfs.h>
#include <linux/string.h>
#include <linux/percpu.h>
#include <linux/cred.h>
#include <linux/rcupdate.h>
#include <linux/sched/signal.h>
#include "pulsecore_internal.h"

/* MGLRU doc: default 0 lets Android lmkd manage pressure; > 3000 ms risks OOMs. */
#define MP_MGLRU_TTL_MAX_MS	5000U
#define MP_TOUCH_TTL_CAP_MS	3000U
#define MP_FG_CHAIN_MASK	(MP_FG_CHAIN_MAX - 1U)
#define MP_SWAP_CLUSTER_MAX	4U	/* max 16 pages = 64 KiB swap-in */
#define MP_ANDROID_APP_UID_MIN	10000U	/* AID_APP_START: exclude root/shell tools */

static atomic_t mp_enabled		= ATOMIC_INIT(1);
static int swappiness_bias;
static unsigned int mglru_min_ttl_ms;
static unsigned int touch_ttl_boost_ms	= 400;
static unsigned int fg_chain_depth	= 2;
static unsigned int compact_gate	= 1;
static unsigned int swapflow_enabled	= 1;
static unsigned int fg_swap_cluster	= 2;	/* 4 pages = 16 KiB */
static unsigned int slabshield_enabled	= 1;

/* 100% lock-free deduplicated foreground-chain TGID ring buffer (4 entries). */
static pid_t fg_tgid_ring[MP_FG_CHAIN_MAX];
static atomic_t fg_ring_pos		= ATOMIC_INIT(0);
static atomic_t fg_last_tgid		= ATOMIC_INIT(0);

static DEFINE_PER_CPU(unsigned long, mp_oom_protections);
static DEFINE_PER_CPU(unsigned long, mp_compact_deferred);
static DEFINE_PER_CPU(unsigned long, mp_swap_fg_boosted);
static DEFINE_PER_CPU(unsigned long, mp_swap_bg_clamped);
static DEFINE_PER_CPU(unsigned long, mp_slab_shielded);
static DEFINE_PER_CPU(unsigned long, mp_fg_switches);

static inline unsigned int mp_tier_touch_ttl_ms(void)
{
	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		return 250U;
	case PC_RAM_4GB:
		return 400U;
	case PC_RAM_8GB:
	default:
		return 800U;
	}
}

static inline unsigned int mp_tier_chain_cap(void)
{
	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		return 1U;
	case PC_RAM_4GB:
		return 2U;
	case PC_RAM_8GB:
	default:
		return MP_FG_CHAIN_MAX;
	}
}

static inline unsigned int mp_tier_swap_cluster_cap(void)
{
	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		return 1U;
	case PC_RAM_4GB:
		return 2U;
	case PC_RAM_8GB:
	default:
		return MP_SWAP_CLUSTER_MAX;
	}
}

static inline int mp_tier_swappiness_offset(void)
{
	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		return 10;
	case PC_RAM_4GB:
		return 0;
	case PC_RAM_8GB:
	default:
		return -15;
	}
}

static void mp_apply_profile(const struct pc_profile_data *cfg)
{
	unsigned int chain_cap = mp_tier_chain_cap();
	unsigned int swap_cap = mp_tier_swap_cluster_cap();
	int bias = clamp(cfg->mp_swappiness_bias + mp_tier_swappiness_offset(),
			 -100, 100);

	WRITE_ONCE(swappiness_bias, bias);
	WRITE_ONCE(mglru_min_ttl_ms, cfg->mp_mglru_min_ttl_ms);
	WRITE_ONCE(touch_ttl_boost_ms,
		   cfg->mp_touch_ttl_boost_ms ? mp_tier_touch_ttl_ms() : 0U);
	WRITE_ONCE(fg_chain_depth,
		   min_t(unsigned int, cfg->mp_fg_chain_depth, chain_cap));
	WRITE_ONCE(fg_swap_cluster,
		   min_t(unsigned int, cfg->mp_fg_swap_cluster, swap_cap));
}

bool mp_task_group_in_fg_chain(struct task_struct *task)
{
	unsigned int depth = READ_ONCE(fg_chain_depth);
	unsigned int pos, i;
	pid_t tgid;

	if (!task || !depth)
		return false;

	tgid = task->tgid;
	if (tgid <= 0)
		return false;

	if (depth > MP_FG_CHAIN_MAX)
		depth = MP_FG_CHAIN_MAX;

	pos = (unsigned int)atomic_read(&fg_ring_pos);
	smp_rmb();
	for (i = 0; i < depth; i++) {
		unsigned int idx = (pos - 1U - i) & MP_FG_CHAIN_MASK;

		if (READ_ONCE(fg_tgid_ring[idx]) == tgid)
			return true;
	}
	return false;
}

/*
 * Record a foreground Android app's TGID into the 100% lock-free deduplicated
 * fg_tgid_ring. Filters out UID < 10000 shell/system helpers so cat/bash/sh
 * never evict real foreground apps, and eliminates 15-char comm collisions.
 * Completely lock-free (safe inside rq->lock).
 */
void pulsecore_mempulse_note_fg_task(struct task_struct *task)
{
	unsigned int idx, i;
	pid_t tgid;
	uid_t uid;

	if (!pc_running() || !atomic_read(&mp_enabled) || !task)
		return;
	if (!READ_ONCE(fg_chain_depth))
		return;

	tgid = task->tgid;
	if (tgid <= 0)
		return;

	/* Zero-contention fast path for repeated ticks from the active app. */
	if ((pid_t)atomic_read(&fg_last_tgid) == tgid)
		return;

	rcu_read_lock();
	uid = __kuid_val(task_uid(task));
	rcu_read_unlock();
	if (uid < MP_ANDROID_APP_UID_MIN)
		return;

	/* Lock-free deduplication across the 4-entry TGID ring. */
	for (i = 0; i < MP_FG_CHAIN_MAX; i++) {
		if (READ_ONCE(fg_tgid_ring[i]) == tgid) {
			atomic_set(&fg_last_tgid, tgid);
			return;
		}
	}

	idx = ((unsigned int)atomic_inc_return(&fg_ring_pos) - 1U) &
	      MP_FG_CHAIN_MASK;
	WRITE_ONCE(fg_tgid_ring[idx], tgid);
	smp_wmb();
	atomic_set(&fg_last_tgid, tgid);
	this_cpu_inc(mp_fg_switches);
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_note_fg_task);

/*
 * Wired into MGLRU lru_gen_age_node() in mm/vmscan.c.
 * PulseLink: RAM-tiered touch reclaim shield (250 ms 3GB / 400 ms 4GB /
 * 800 ms 8GB) during active touch/scroll, immediately auto-dropping to 0 ms
 * whenever memory pressure >= 256, PulseGuard is degraded, or OOM is active.
 */
unsigned int pulsecore_mempulse_mglru_ttl_ms(unsigned int fallback_ms)
{
	unsigned int cfg_ttl, ttl, cap;

	if (!pc_running() || !atomic_read(&mp_enabled))
		return fallback_ms;

	/* Drop working-set TTL immediately under pressure or active OOM. */
	if (pulsecore_memsched_pressure() >= 256 ||
	    pulsecore_guard_is_degraded() ||
	    pg_oom_active())
		return 0;

	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		cap = 500U;
		break;
	case PC_RAM_4GB:
		cap = 1000U;
		break;
	case PC_RAM_8GB:
	default:
		cap = MP_TOUCH_TTL_CAP_MS;
		break;
	}

	cfg_ttl = READ_ONCE(mglru_min_ttl_ms);
	ttl = min(cfg_ttl ? cfg_ttl : fallback_ms, cap);
	if (pulsecore_framepulse_boost_active()) {
		unsigned int extra = READ_ONCE(touch_ttl_boost_ms);

		if (extra && ttl < cap)
			ttl = min(ttl + extra, cap);
	}
	return ttl;
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_mglru_ttl_ms);

/*
 * Wired into both MGLRU get_swappiness() and classic get_scan_count().
 * I/O-aware 3-tier ZRAM swappiness (v2.0.0):
 * - 3GB: keep swappiness >= 110 and bias upward when PSI_IO rises so cold
 *   anon swaps to in-RAM lz4kd ZRAM instead of evicting APK/DEX/SO code cache.
 * - 4GB: floor >= 60, gentle foreground direct-reclaim reduction when calm.
 * - 8GB: lower default bias (-15), generous file-cache retention.
 */
int pulsecore_mempulse_effective_swappiness(int base)
{
	enum pc_ram_tier tier = pc_ram_tier();
	int sw, io_pres;

	if (!pc_running() || !atomic_read(&mp_enabled))
		return base;

	sw = base + READ_ONCE(swappiness_bias);
	io_pres = pulsecore_memsched_io_pressure();

	if (tier == PC_RAM_3GB) {
		if (sw < 110)
			sw = 110;
		if (io_pres >= 384)
			sw += 40;
		else if (io_pres >= 192)
			sw += 25;
		return clamp(sw, 110, 175);
	}

	if (io_pres >= 256) {
		sw += 15;
	} else if (io_pres < 192 && !current_is_kswapd() && current->signal &&
		   READ_ONCE(current->signal->oom_score_adj) <= 200) {
		sw = max(sw - 20, 20);
	}
	if (tier == PC_RAM_4GB && sw < 60)
		sw = 60;
	return clamp(sw, 0, 200);
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_effective_swappiness);

/*
 * Wired into mm/oom_kill.c AFTER oom_badness() (runs in preemptible context).
 * Protects Android foreground/visible tasks (oom_score_adj <= 100) and
 * recently-active foreground-chain tasks from premature OOM selection.
 */
bool pulsecore_mempulse_task_is_protected(struct task_struct *task)
{
	bool prot = false;
	bool severe = pulsecore_guard_is_degraded() ||
		      pulsecore_memsched_pressure() >= 768;

	if (!pc_running() || !atomic_read(&mp_enabled) || !task)
		return false;

	/* On severe pressure / degraded low-RAM, only protect essential system/audio/adj<=0. */
	if (task->signal) {
		short adj = READ_ONCE(task->signal->oom_score_adj);

		if (adj <= (severe ? 0 : 100))
			prot = true;
	}

	if (!prot && pulsecore_is_audio_thread(task))
		prot = true;

	if (!prot && !severe && mp_task_group_in_fg_chain(task))
		prot = true;

	if (prot)
		this_cpu_inc(mp_oom_protections);

	return prot;
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_task_is_protected);

/*
 * CompactGuard: gates Linux 5.9+ proactive compaction (mm/compaction.c) so
 * kcompactd yields during touch/scroll/app-launch bursts, thermal throttling
 * (< 50% ThermFlow headroom), or PulseGuard guarded/degraded states, and
 * resumes cleanly during quiet idle windows.
 */
bool pulsecore_mempulse_allow_proactive_compact(void)
{
	if (!pc_running() || !atomic_read(&mp_enabled) ||
	    !READ_ONCE(compact_gate))
		return true;

	/* Allow proactive compaction on screen-off or sustained gaming thumb-hold. */
	if (!pulsecore_screen_is_on() || pulsecore_framepulse_is_thumb_hold())
		return true;

	/* Never starve kcompactd under low-RAM/degraded fragmentation pressure. */
	if (pulsecore_guard_is_degraded() ||
	    (pc_is_low_ram() && pulsecore_memsched_pressure() >= 384))
		return true;

	if (pulsecore_framepulse_boost_active() ||
	    pulsecore_thermflow_headroom() < (PC_FP_ONE / 2) ||
	    pulsecore_guard_boost_scale() < PC_FP_ONE) {
		this_cpu_inc(mp_compact_deferred);
		return false;
	}
	return true;
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_allow_proactive_compact);

/*
 * SwapFlow: task-aware ZRAM swap-in readahead cluster sizing (mm/swap_state.c).
 * - Foreground, recent multitasking-chain, launching, or BinderPulse tasks get
 *   batched swap-in (fg_swap_cluster, e.g. 4-8 pages/fault) for snappy app
 *   resumes even when vm.page-cluster=0.
 * - Background tasks get clamped to 0 (single-page fault) under interaction or
 *   memory pressure so ZRAM decompression and RAM stay dedicated to active apps.
 */
unsigned int pulsecore_mempulse_swap_cluster(struct task_struct *task,
					     unsigned int base_cluster)
{
	bool is_fg = false;
	bool is_bg = false;

	if (!pc_running() || !atomic_read(&mp_enabled) ||
	    !READ_ONCE(swapflow_enabled) || !task)
		return base_cluster;

	if (task->flags & (PF_KTHREAD | PF_KSWAPD | PF_MEMALLOC | PF_EXITING))
		return base_cluster;

	if (pulsecore_binderpulse_is_boosted(task) ||
	    pulsecore_is_audio_thread(task) ||
	    mp_task_group_in_fg_chain(task)) {
		is_fg = true;
	} else if (task->policy == SCHED_BATCH || task->policy == SCHED_IDLE ||
		   task_nice(task) >= 5) {
		is_bg = true;
	} else if (likely(task->signal)) {
		short adj = READ_ONCE(task->signal->oom_score_adj);

		if (adj <= 100)
			is_fg = true;
		else if (adj > 200)
			is_bg = true;
	}

	if (is_fg && !pulsecore_guard_is_degraded()) {
		unsigned int target = min_t(unsigned int,
					    READ_ONCE(fg_swap_cluster),
					    MP_SWAP_CLUSTER_MAX);

		if ((pulsecore_guard_boost_scale() < PC_FP_ONE ||
		     pulsecore_memsched_pressure() >= 512) && target > 1)
			target = 1;
		if (target > base_cluster) {
			this_cpu_inc(mp_swap_fg_boosted);
			return target;
		}
		return base_cluster;
	}

	if (is_bg && base_cluster > 0 &&
	    (pulsecore_framepulse_boost_active() ||
	     pulsecore_memsched_pressure() >= 128 ||
	     (pc_is_low_ram() && pulsecore_memsched_io_pressure() >= 192) ||
	     pulsecore_profile() == PC_PROFILE_BATTERY)) {
		this_cpu_inc(mp_swap_bg_clamped);
		return 0;
	}

	return base_cluster;
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_swap_cluster);

/*
 * SlabShield: multitasking VFS dentry/inode cache preservation (mm/vmscan.c).
 * Only called for I/O-backed shrinkers (shrinker->seeks > 0). Never interferes
 * with emergency reclaim (priority < 6) or PulseGuard degraded mode so OOM
 * safety is untouched; halves gentle background slab eviction during active
 * touch/launch or mild pressure so recent apps keep hot file metadata in RAM.
 */
unsigned long long pulsecore_mempulse_scale_slab_scan(unsigned long long delta,
						      int priority)
{
	if (!pc_running() || !atomic_read(&mp_enabled) ||
	    !READ_ONCE(slabshield_enabled) || delta <= 1 || priority < 6)
		return delta;

	if (!pulsecore_screen_is_on())
		return delta;

	if (pulsecore_guard_boost_scale() < PC_FP_ONE)
		return delta;

	if (pc_is_low_ram() && (pulsecore_memsched_pressure() >= 128 ||
				pulsecore_memsched_io_pressure() >= 192))
		return delta;

	if (pc_ram_tier() != PC_RAM_8GB) {
		if (pulsecore_framepulse_boost_active() ||
		    pulsecore_game_is_active()) {
			this_cpu_inc(mp_slab_shielded);
			return max_t(unsigned long long, delta >> 1, 1ULL);
		}
		return delta;
	}

	if (pulsecore_framepulse_boost_active() ||
	    pulsecore_game_is_active() ||
	    pulsecore_memsched_pressure() < 512) {
		this_cpu_inc(mp_slab_shielded);
		return max_t(unsigned long long, delta >> 1, 1ULL);
	}

	return delta;
}
EXPORT_SYMBOL_GPL(pulsecore_mempulse_scale_slab_scan);

int mp_telemetry_snprint(char *buf, size_t size)
{
	unsigned long oom_prot = 0, cdef = 0, sw_fg = 0, sw_bg = 0;
	unsigned long slab = 0, switches = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		oom_prot += per_cpu(mp_oom_protections, cpu);
		cdef += per_cpu(mp_compact_deferred, cpu);
		sw_fg += per_cpu(mp_swap_fg_boosted, cpu);
		sw_bg += per_cpu(mp_swap_bg_clamped, cpu);
		slab += per_cpu(mp_slab_shielded, cpu);
		switches += per_cpu(mp_fg_switches, cpu);
	}

	return scnprintf(buf, size,
			 "mp_enabled=%d\nmp_mglru_ttl_ms=%u\nmp_swappiness=%d\nmp_oom_protections=%lu\nmp_compact_deferred=%lu\nmp_swap_fg=%lu\nmp_swap_bg=%lu\nmp_slab_shielded=%lu\nmp_fg_switches=%lu\n",
			 atomic_read(&mp_enabled),
			 pulsecore_mempulse_mglru_ttl_ms(READ_ONCE(mglru_min_ttl_ms)),
			 pulsecore_mempulse_effective_swappiness(vm_swappiness),
			 oom_prot, cdef, sw_fg, sw_bg, slab, switches);
}

static ssize_t enabled_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&mp_enabled));
}
static ssize_t enabled_store(struct kobject *k, struct kobj_attribute *a,
			     const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&mp_enabled, v ? 1 : 0);
	return count;
}
static struct kobj_attribute mp_attr_enabled =
	__ATTR(enabled, 0644, enabled_show, enabled_store);

#define MP_UINT_RW(_name, _var, _max)					\
static ssize_t _name##_show(struct kobject *k, struct kobj_attribute *a, \
			    char *buf)					\
{									\
	return scnprintf(buf, PAGE_SIZE, "%u\n", READ_ONCE(_var));	\
}									\
static ssize_t _name##_store(struct kobject *k, struct kobj_attribute *a, \
			     const char *buf, size_t count)		\
{									\
	unsigned int v;							\
	if (kstrtouint(buf, 0, &v) || v > _max)				\
		return -EINVAL;						\
	WRITE_ONCE(_var, v);						\
	return count;							\
}									\
static struct kobj_attribute mp_attr_##_name = __ATTR(_name, 0644,	\
		_name##_show, _name##_store);

static ssize_t swappiness_bias_show(struct kobject *k, struct kobj_attribute *a,
				    char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", READ_ONCE(swappiness_bias));
}
static ssize_t swappiness_bias_store(struct kobject *k, struct kobj_attribute *a,
				     const char *buf, size_t count)
{
	int v;

	if (kstrtoint(buf, 0, &v) || v < -100 || v > 100)
		return -EINVAL;
	WRITE_ONCE(swappiness_bias, v);
	return count;
}
static struct kobj_attribute mp_attr_swappiness_bias =
	__ATTR(swappiness_bias, 0644, swappiness_bias_show, swappiness_bias_store);

MP_UINT_RW(mglru_min_ttl_ms, mglru_min_ttl_ms, MP_MGLRU_TTL_MAX_MS)
MP_UINT_RW(touch_ttl_boost_ms, touch_ttl_boost_ms, 2000)
MP_UINT_RW(fg_chain_depth, fg_chain_depth, MP_FG_CHAIN_MAX)
MP_UINT_RW(compact_gate, compact_gate, 1)
MP_UINT_RW(swapflow_enabled, swapflow_enabled, 1)
MP_UINT_RW(fg_swap_cluster, fg_swap_cluster, MP_SWAP_CLUSTER_MAX)
MP_UINT_RW(slabshield_enabled, slabshield_enabled, 1)

static ssize_t fg_chain_show(struct kobject *k, struct kobj_attribute *a,
			     char *buf)
{
	unsigned int pos = (unsigned int)atomic_read(&fg_ring_pos);
	ssize_t len = 0;
	unsigned int i;

	smp_rmb();
	for (i = 0; i < MP_FG_CHAIN_MAX; i++) {
		unsigned int idx = (pos - 1U - i) & MP_FG_CHAIN_MASK;
		pid_t tgid = READ_ONCE(fg_tgid_ring[idx]);

		if (tgid > 0)
			len += scnprintf(buf + len, PAGE_SIZE - len,
					 "%s%d", len ? " " : "", tgid);
	}
	len += scnprintf(buf + len, PAGE_SIZE - len, "\n");
	return len;
}
static struct kobj_attribute mp_attr_fg_chain = __ATTR_RO(fg_chain);

static ssize_t stats_show(struct kobject *k, struct kobj_attribute *a,
			  char *buf)
{
	const struct pc_hw_profile *hw = pc_hw_profile();
	unsigned long oom_prot = 0, cdef = 0, sw_fg = 0, sw_bg = 0;
	unsigned long slab = 0, switches = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		oom_prot += per_cpu(mp_oom_protections, cpu);
		cdef += per_cpu(mp_compact_deferred, cpu);
		sw_fg += per_cpu(mp_swap_fg_boosted, cpu);
		sw_bg += per_cpu(mp_swap_bg_clamped, cpu);
		slab += per_cpu(mp_slab_shielded, cpu);
		switches += per_cpu(mp_fg_switches, cpu);
	}

	return scnprintf(buf, PAGE_SIZE,
			 "ram_mb=%lu ram_tier=%s effective_swappiness=%d mglru_ttl_ms=%u touch_boost_ms=%u fg_chain_depth=%u fg_swap_cluster=%u oom_protections=%lu compact_deferred=%lu swap_fg=%lu swap_bg=%lu slab_shielded=%lu fg_switches=%lu\n",
			 hw->ram_mb,
			 pc_ram_tier_name(hw->ram_tier),
			 pulsecore_mempulse_effective_swappiness(vm_swappiness),
			 READ_ONCE(mglru_min_ttl_ms),
			 READ_ONCE(touch_ttl_boost_ms),
			 READ_ONCE(fg_chain_depth),
			 READ_ONCE(fg_swap_cluster),
			 oom_prot, cdef, sw_fg, sw_bg, slab, switches);
}
static struct kobj_attribute mp_attr_stats = __ATTR_RO(stats);

static struct attribute *mp_attrs[] = {
	&mp_attr_enabled.attr,
	&mp_attr_swappiness_bias.attr,
	&mp_attr_mglru_min_ttl_ms.attr,
	&mp_attr_touch_ttl_boost_ms.attr,
	&mp_attr_fg_chain_depth.attr,
	&mp_attr_compact_gate.attr,
	&mp_attr_swapflow_enabled.attr,
	&mp_attr_fg_swap_cluster.attr,
	&mp_attr_slabshield_enabled.attr,
	&mp_attr_fg_chain.attr,
	&mp_attr_stats.attr,
	NULL,
};
ATTRIBUTE_GROUPS(mp);

static struct kobj_type mp_ktype = {
	.sysfs_ops	= &kobj_sysfs_ops,
	.release	= pc_static_kobj_release,
	.default_groups = mp_groups,
};

int __init mempulse_init(void)
{
	int ret;

	pc_subsystems[PC_SUBSYS_MEMPULSE].apply_profile = mp_apply_profile;
	ret = kobject_init_and_add(&pc_subsystems[PC_SUBSYS_MEMPULSE].kobj,
				   &mp_ktype, pc_root_kobj, "%s",
				   pc_subsystems[PC_SUBSYS_MEMPULSE].name);
	if (!ret)
		pc_subsystems[PC_SUBSYS_MEMPULSE].registered = true;
	return ret;
}

void mempulse_exit(void)
{
	if (pc_subsystems[PC_SUBSYS_MEMPULSE].registered) {
		kobject_put(&pc_subsystems[PC_SUBSYS_MEMPULSE].kobj);
		pc_subsystems[PC_SUBSYS_MEMPULSE].registered = false;
	}
}
