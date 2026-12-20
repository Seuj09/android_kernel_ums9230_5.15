/* SPDX-License-Identifier: GPL-2.0 */
/*
 * PulseGuard (v2.0.0): self-healing stability supervisor & panic blackbox.
 *
 * Computes a lock-free stability health score (0..100) cached over a 20 ms TTL
 * strictly from MemSched TruePSI memory pressure (3-tier RAM weights: 40/32/22),
 * PSI IO thrashing, and recent OOM events (zero thermal double-counting —
 * ThermFlow already scales headroom 0..1024 smoothly):
 *   NORMAL   (>= 70):              100% boost scale (1024)
 *   GUARDED  (35..69, exit >= 74):  50% boost scale (512)
 *   DEGRADED (< 35, exit >= 41):    25% boost scale (256) on pressure/IO
 *                                  degraded; 0% boost scale (0) strictly when
 *                                  pg_oom_recent > 0 (maximizes kswapd reclaim
 *                                  discount and sheds all boosts).
 *
 * Also registers a zero-allocation panic_notifier_list flight recorder so any
 * kernel panic dumps a 1-line PulseCore telemetry summary into dmesg/ramoops.
 */
#define pr_fmt(fmt) "pulseguard: " fmt

#include <linux/module.h>
#include <linux/notifier.h>
#include <linux/panic_notifier.h>
#include <linux/jiffies.h>
#include <linux/atomic.h>
#include <linux/sysfs.h>
#include <linux/ratelimit.h>
#include "pulsecore_internal.h"

enum pg_state {
	PG_STATE_NORMAL = 0,
	PG_STATE_GUARDED,
	PG_STATE_DEGRADED,
	PG_STATE_MAX,
};

static const char * const pg_state_names[PG_STATE_MAX] = {
	"normal", "guarded", "degraded",
};

static atomic_t pg_enabled		= ATOMIC_INIT(1);
static atomic_t pg_state		= ATOMIC_INIT(PG_STATE_NORMAL);
static atomic_t pg_last_score		= ATOMIC_INIT(100);
static atomic_t pg_guard_trips		= ATOMIC_INIT(0);
static atomic_t pg_oom_total		= ATOMIC_INIT(0);
static atomic_t pg_oom_recent		= ATOMIC_INIT(0);
static atomic_long_t pg_oom_decay_jiffies = ATOMIC_LONG_INIT(0);
static atomic_long_t pg_next_eval_jiffies = ATOMIC_LONG_INIT(0);

static unsigned int pg_guarded_thresh	= 70;
static unsigned int pg_degraded_thresh	= 35;

static int pg_evaluate_locked_free(bool force);

static int pg_oom_penalty_now(void)
{
	int recent = atomic_read(&pg_oom_recent);
	unsigned long now, last, step = 10 * HZ;

	if (recent <= 0)
		return 0;

	now = jiffies;
	last = (unsigned long)atomic_long_read(&pg_oom_decay_jiffies);
	if (time_after_eq(now, last + step)) {
		unsigned int dec = (unsigned int)min_t(unsigned long,
						       (now - last) / step, 4UL);

		if (dec && atomic_long_cmpxchg(&pg_oom_decay_jiffies, (long)last,
					       (long)(last + dec * step)) == (long)last) {
			int old, next;

			do {
				old = atomic_read(&pg_oom_recent);
				next = (old > (int)dec) ? (old - (int)dec) : 0;
			} while (atomic_cmpxchg(&pg_oom_recent, old, next) != old);
			recent = next;
		}
	}

	return min(recent * 20, 40);
}

void pulsecore_guard_note_oom(void)
{
	int old, next;

	atomic_inc(&pg_oom_total);
	atomic_long_set(&pg_oom_decay_jiffies, (long)jiffies);
	do {
		old = atomic_read(&pg_oom_recent);
		if (old >= 4)
			break;
		next = old + 1;
	} while (atomic_cmpxchg(&pg_oom_recent, old, next) != old);

	/* Bypass 20 ms cache immediately on OOM so boosts shed without delay. */
	atomic_long_set(&pg_next_eval_jiffies, (long)(jiffies - 1));
	if (pc_running() && atomic_read(&pg_enabled))
		pg_evaluate_locked_free(true);
}
EXPORT_SYMBOL_GPL(pulsecore_guard_note_oom);

bool pg_oom_active(void)
{
	return atomic_read(&pg_oom_recent) > 0;
}

static int pg_ram_pressure_weight(void)
{
	switch (pc_ram_tier()) {
	case PC_RAM_3GB:
		return 40;
	case PC_RAM_4GB:
		return 32;
	case PC_RAM_8GB:
	default:
		return 22;
	}
}

static int pg_evaluate_locked_free(bool force)
{
	unsigned long now = jiffies;
	unsigned long ttl = max_t(unsigned long, msecs_to_jiffies(20), 1UL);
	int pressure, io_pres, pres_weight, pres_pen;
	int oom_pen, io_weight, io_pen, score, prev, next, deg_th, grd_th;

	if (!force) {
		unsigned long next_eval =
			(unsigned long)atomic_long_read(&pg_next_eval_jiffies);

		if (time_before(now, next_eval))
			return atomic_read(&pg_state);
		if (atomic_long_cmpxchg(&pg_next_eval_jiffies, (long)next_eval,
					(long)(now + ttl)) != (long)next_eval)
			return atomic_read(&pg_state);
	} else {
		atomic_long_set(&pg_next_eval_jiffies, (long)(now + ttl));
	}

	pressure = pulsecore_memsched_pressure();
	io_pres = pulsecore_memsched_io_pressure();
	pres_weight = pg_ram_pressure_weight();
	pres_pen = (int)((clamp(pressure, 0, (int)PC_FP_ONE) * pres_weight) >> 10);
	oom_pen = pg_oom_penalty_now();
	io_weight = (oom_pen == 0 && pc_is_ufs()) ? 20 : 25;
	io_pen = (int)((clamp(io_pres, 0, (int)PC_FP_ONE) * io_weight) >> 10);
	score = clamp(100 - pres_pen - io_pen - oom_pen, 0, 100);
	prev = atomic_read(&pg_state);
	next = prev;
	deg_th = (int)READ_ONCE(pg_degraded_thresh);
	grd_th = (int)READ_ONCE(pg_guarded_thresh);

	if (score != atomic_read(&pg_last_score))
		atomic_set(&pg_last_score, score);

	if (score < deg_th) {
		next = PG_STATE_DEGRADED;
	} else if (prev == PG_STATE_DEGRADED) {
		if (score >= deg_th + 6)
			next = (score < grd_th) ? PG_STATE_GUARDED : PG_STATE_NORMAL;
	} else if (score < grd_th) {
		next = PG_STATE_GUARDED;
	} else if (prev == PG_STATE_GUARDED) {
		if (score >= grd_th + 4)
			next = PG_STATE_NORMAL;
	} else {
		next = PG_STATE_NORMAL;
	}

	if (next != prev && atomic_cmpxchg(&pg_state, prev, next) == prev) {
		if (next == PG_STATE_DEGRADED) {
			int oom_rec = atomic_read(&pg_oom_recent);

			atomic_inc(&pg_guard_trips);
			pr_warn_ratelimited("degraded (health=%d pressure=%d io_pressure=%d oom=%d), scale=%u\n",
					    score, pressure, io_pres,
					    oom_rec,
					    oom_rec > 0 ? 0U : (PC_FP_ONE / 4));
		} else if (prev == PG_STATE_DEGRADED) {
			pr_info_ratelimited("recovered to %s (health=%d)\n",
					    pg_state_names[next], score);
		}
	}

	return next;
}

unsigned int pulsecore_guard_boost_scale(void)
{
	int st;

	if (!pc_running() || !atomic_read(&pg_enabled))
		return PC_FP_ONE;

	st = pg_evaluate_locked_free(false);
	if (st == PG_STATE_DEGRADED)
		return atomic_read(&pg_oom_recent) > 0 ? 0 : (PC_FP_ONE / 4);
	if (st == PG_STATE_GUARDED)
		return PC_FP_ONE / 2;
	return PC_FP_ONE;
}
EXPORT_SYMBOL_GPL(pulsecore_guard_boost_scale);

bool pulsecore_guard_is_degraded(void)
{
	if (!pc_running() || !atomic_read(&pg_enabled))
		return false;
	return pg_evaluate_locked_free(false) == PG_STATE_DEGRADED;
}
EXPORT_SYMBOL_GPL(pulsecore_guard_is_degraded);

/* Zero-allocation flight recorder: logs PulseCore state into dmesg/ramoops on panic. */
static int pg_panic_cb(struct notifier_block *nb, unsigned long action, void *data)
{
	const struct pc_hw_profile *hw = pc_hw_profile();
	int st = atomic_read(&pg_state);

	if (st < 0 || st >= PG_STATE_MAX)
		st = PG_STATE_NORMAL;

	pr_emerg("PulseCore %s blackbox: enabled=%d profile=%s hw=%s/%s/%s/%uHz guard=%s health=%d trips=%d headroom=%u pressure=%d io_pressure=%d oom=%d launch=%d boost=%d\n",
		 PULSECORE_VERSION,
		 pc_running() ? 1 : 0,
		 pulsecore_profile_name(pulsecore_profile()),
		 pc_ram_tier_name(hw->ram_tier),
		 pc_is_ufs() ? "UFS" : "eMMC",
		 pc_device_name(hw->device),
		 hw->panel_refresh_hz,
		 pg_state_names[st],
		 atomic_read(&pg_last_score),
		 atomic_read(&pg_guard_trips),
		 pulsecore_thermflow_headroom(),
		 pulsecore_memsched_pressure(),
		 pulsecore_memsched_io_pressure(),
		 atomic_read(&pg_oom_total),
		 pulsecore_framepulse_launch_active() ? 1 : 0,
		 pulsecore_framepulse_boost_active() ? 1 : 0);
	return NOTIFY_DONE;
}

static struct notifier_block pg_panic_nb = {
	.notifier_call = pg_panic_cb,
};
static bool pg_panic_registered;

int pg_telemetry_snprint(char *buf, size_t size)
{
	const struct pc_hw_profile *hw = pc_hw_profile();
	int st = pg_evaluate_locked_free(true);

	if (st < 0 || st >= PG_STATE_MAX)
		st = PG_STATE_NORMAL;

	return scnprintf(buf, size,
			 "pg_enabled=%d\npg_state=%s\npg_health=%d\npg_io_pressure=%d\npg_hw_profile=%s_%s_%s_%uHz\npg_trips=%d\npg_oom_total=%d\npg_oom_recent=%d\n",
			 atomic_read(&pg_enabled),
			 pg_state_names[st],
			 atomic_read(&pg_last_score),
			 pulsecore_memsched_io_pressure(),
			 pc_ram_tier_name(hw->ram_tier),
			 pc_is_ufs() ? "UFS" : "eMMC",
			 pc_device_name(hw->device),
			 hw->panel_refresh_hz,
			 atomic_read(&pg_guard_trips),
			 atomic_read(&pg_oom_total),
			 atomic_read(&pg_oom_recent));
}

static ssize_t enabled_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&pg_enabled));
}
static ssize_t enabled_store(struct kobject *k, struct kobj_attribute *a,
			     const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&pg_enabled, v ? 1 : 0);
	return count;
}
static struct kobj_attribute pg_attr_enabled =
	__ATTR(enabled, 0644, enabled_show, enabled_store);

static ssize_t health_score_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	pg_evaluate_locked_free(true);
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&pg_last_score));
}
static struct kobj_attribute pg_attr_health = __ATTR_RO(health_score);

static ssize_t state_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	int st = pg_evaluate_locked_free(true);

	if (st < 0 || st >= PG_STATE_MAX)
		st = PG_STATE_NORMAL;
	return scnprintf(buf, PAGE_SIZE, "%s\n", pg_state_names[st]);
}
static struct kobj_attribute pg_attr_state = __ATTR_RO(state);

static ssize_t stats_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	const struct pc_hw_profile *hw = pc_hw_profile();
	int st = pg_evaluate_locked_free(true);

	if (st < 0 || st >= PG_STATE_MAX)
		st = PG_STATE_NORMAL;
	return scnprintf(buf, PAGE_SIZE,
			 "state=%s health=%d scale=%u trips=%d oom_total=%d oom_recent=%d hw=%s/%s/%s/%uHz\n",
			 pg_state_names[st],
			 atomic_read(&pg_last_score),
			 pulsecore_guard_boost_scale(),
			 atomic_read(&pg_guard_trips),
			 atomic_read(&pg_oom_total),
			 atomic_read(&pg_oom_recent),
			 pc_ram_tier_name(hw->ram_tier),
			 pc_is_ufs() ? "UFS" : "eMMC",
			 pc_device_name(hw->device),
			 hw->panel_refresh_hz);
}
static struct kobj_attribute pg_attr_stats = __ATTR_RO(stats);

static struct attribute *pg_attrs[] = {
	&pg_attr_enabled.attr,
	&pg_attr_health.attr,
	&pg_attr_state.attr,
	&pg_attr_stats.attr,
	NULL,
};
ATTRIBUTE_GROUPS(pg);

static struct kobj_type pg_ktype = {
	.sysfs_ops	= &kobj_sysfs_ops,
	.release	= pc_static_kobj_release,
	.default_groups = pg_groups,
};

int __init pulseguard_init(void)
{
	int ret;

	atomic_long_set(&pg_oom_decay_jiffies, (long)jiffies);
	atomic_long_set(&pg_next_eval_jiffies, (long)(jiffies - 1));
	ret = kobject_init_and_add(&pc_subsystems[PC_SUBSYS_PULSEGUARD].kobj,
				   &pg_ktype, pc_root_kobj, "%s",
				   pc_subsystems[PC_SUBSYS_PULSEGUARD].name);
	if (ret)
		return ret;

	pc_subsystems[PC_SUBSYS_PULSEGUARD].registered = true;
	if (!atomic_notifier_chain_register(&panic_notifier_list, &pg_panic_nb))
		pg_panic_registered = true;
	return 0;
}

void pulseguard_exit(void)
{
	if (pg_panic_registered) {
		atomic_notifier_chain_unregister(&panic_notifier_list, &pg_panic_nb);
		pg_panic_registered = false;
	}
	if (pc_subsystems[PC_SUBSYS_PULSEGUARD].registered) {
		kobject_put(&pc_subsystems[PC_SUBSYS_PULSEGUARD].kobj);
		pc_subsystems[PC_SUBSYS_PULSEGUARD].registered = false;
	}
}
