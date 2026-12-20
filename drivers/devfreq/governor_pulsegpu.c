// SPDX-License-Identifier: GPL-2.0
/*
 * PulseGPU (PulseCore v1.3.1 — "PulseSync-X") — Closed-loop GPU/devfreq governor:
 *  - FrameSmooth: asymmetric Exponential Moving Average (instant attack on
 *    rising GPU frames, smooth 3/4 decay across inter-frame VSync gaps so
 *    30/60/90 FPS games don't prematurely downclock without baking on idle).
 *  - FrameLead: noise-gated GPU load velocity boost (delta >= 4%).
 *  - FrameLock: fixed anti-yo-yo hold (arms strictly on upward transitions or
 *    genuine >= up_th demand, eliminating infinite self-re-arming at 650 MHz).
 *  - FrameRateSense (PulseSync-X): reads zero-polling DRM VBlank refresh rate
 *    from FramePulse — tightens GPU upthreshold (-6%) at >= 75 Hz to meet
 *    11.1 ms 90 Hz deadlines, and releases FrameLock early on static screens.
 *  - BusPulse (PulseSync-X): cross-domain GPU -> LPDDR4X bandwidth pre-emption.
 *    Dynamically resolves sprd_ddr_dvfs scene voting (zero link dependency) to
 *    pre-vote 1333 MHz ("boost") on rising/90Hz GPU bursts and unlock the
 *    dormant factory-calibrated 1600 MHz LPDDR4X-3200 OPP ("top" / 0xBACD)
 *    strictly during thermally-safe GPU-bound saturation, unvoting immediately
 *    on idle, screen-off, or thermal pressure.
 *  - GPU-Sync (FEAS-Lite, v1.3.0): detects sustained GPU-bound saturation
 *    (>= 90% max_freq & smooth_busy >= 85% for >= 2 consecutive polls) and
 *    exports pulsecore_pulsegpu_is_gpu_bound() so PulseGov can shed excess
 *    big-core thermal margin when warming, preserving Mali-G57 clock headroom.
 *  - Interactive FramePulse/LaunchPulse/Sustained Gaming floor & DualTherm x
 *    PulseGuard thermal/stability self-scaling.
 *
 * 100% GKI 5.4 KMI-safe: zero changes to struct devfreq (tracks per-device
 * state in a small internal slot table). Strictly opt-in per devfreq node.
 */
#define pr_fmt(fmt) "pulsegpu: " fmt

#include <linux/errno.h>
#include <linux/module.h>
#include <linux/devfreq.h>
#include <linux/jiffies.h>
#include <linux/math64.h>
#include <linux/atomic.h>
#include <linux/percpu.h>
#include <linux/mutex.h>
#include <linux/spinlock.h>
#include <linux/workqueue.h>
#include <linux/pulsecore.h>
#include "governor.h"

#define PGPU_MAX_DEVS		8U
#define PGPU_LEAD_MIN_DELTA	4U
#define PGPU_GAME_FLOOR_BUSY	25U	/* real 3D frame load (not 2D redraw) */
#define PGPU_BOUND_BUSY_HI	85U	/* GPU-bound enter threshold (%) */
#define PGPU_BOUND_BUSY_LO	75U	/* GPU-bound exit hysteresis (%) */
#define PGPU_BOUND_STREAK	4U	/* 4 x 20ms = 80ms sustained GPU-bound */
#define PGPU_FEAS_BUSY_MIN	45U	/* start proportional FEAS scaling (%) */
#define PGPU_HIGH_HZ_THRESH	75U	/* >= 75 Hz display triggers tighter ramp */
#define PGPU_HIGH_HZ_UP_DELTA	6U	/* -6% upthreshold at 90 Hz (11.1 ms) */
#define PGPU_DDR_MIN_GPU_HZ	300000000UL	/* guard: real GPU devfreq only */

enum pgpu_ddr_tier {
	PGPU_DDR_AUTO = 0,	/* release PulseGPU vote -> hardware auto-DFS */
	PGPU_DDR_HIGH = 1,	/* "boost" (1333 MHz LPDDR4X pre-emption) */
	PGPU_DDR_TOP  = 2,	/* "top" (0xBACD = 1600 MHz LPDDR4X-3200) */
};

struct pgpu_slot {
	struct devfreq	*df;
	unsigned int	prev_busy_pct;
	unsigned int	ema_busy_x16;	/* fixed-point busy_pct << 4 */
	unsigned long	hold_until_jiffies;
	unsigned long	held_freq;
	u8		gpu_bound_streak;
};

static struct pgpu_slot pgpu_slots[PGPU_MAX_DEVS];
static DEFINE_SPINLOCK(pgpu_slots_lock);
static atomic_t pgpu_active_devs = ATOMIC_INIT(0);
static atomic_t pgpu_gpu_bound = ATOMIC_INIT(0);
static atomic_t pgpu_load_pct = ATOMIC_INIT(0);
static atomic_t pgpu_feas_pressure = ATOMIC_INIT(0); /* 0..256 full FEAS */
static DEFINE_PER_CPU(unsigned long, pgpu_stat_polls);
static DEFINE_PER_CPU(unsigned long, pgpu_stat_boosts);
static DEFINE_PER_CPU(unsigned long, pgpu_stat_leads);

/* BusPulse (PulseSync-X): async cross-domain GPU -> LPDDR4X scene voter. */
static DEFINE_MUTEX(pgpu_ddr_lock);
static atomic_t pgpu_ddr_want_tier = ATOMIC_INIT(PGPU_DDR_AUTO);
static atomic_t pgpu_ddr_cur_tier = ATOMIC_INIT(PGPU_DDR_AUTO);
static unsigned long pgpu_ddr_votes_hi;
static unsigned long pgpu_ddr_votes_top;
static pulsecore_ddr_scene_fn pgpu_ddr_req_fn;
static pulsecore_ddr_scene_fn pgpu_ddr_exit_fn;
static bool pgpu_ddr_syms_ready;

static void pgpu_ddr_work_fn(struct work_struct *work);
static DECLARE_WORK(pgpu_ddr_work, pgpu_ddr_work_fn);

/* Optional live sysfs overrides (/sys/module/governor_pulsegpu/parameters/); 0 = follow profile. */
static unsigned int upthreshold_override;
static unsigned int downdiff_override;
static unsigned int slope_gain_override;
static unsigned int hold_ms_override;
static unsigned int floor_pct_override;
static unsigned int buspulse_enable = 1;

module_param(upthreshold_override, uint, 0644);
module_param(downdiff_override, uint, 0644);
module_param(slope_gain_override, uint, 0644);
module_param(hold_ms_override, uint, 0644);
module_param(floor_pct_override, uint, 0644);
module_param(buspulse_enable, uint, 0644);

/*
 * CFI-safe registration hook called by sprd_ddr_dvfs.ko (sprd_governor_vote.c)
 * when loaded. Using explicit typed function pointers instead of __symbol_get()
 * guarantees Clang CFI jump-table validation passes under CONFIG_CFI_CLANG=y.
 */
void pulsecore_pulsegpu_register_ddr_ops(pulsecore_ddr_scene_fn req_fn,
					 pulsecore_ddr_scene_fn exit_fn)
{
	if (!req_fn || !exit_fn)
		return;

	mutex_lock(&pgpu_ddr_lock);
	pgpu_ddr_req_fn = req_fn;
	pgpu_ddr_exit_fn = exit_fn;
	pgpu_ddr_syms_ready = true;
	mutex_unlock(&pgpu_ddr_lock);

	pr_info("BusPulse registered CFI-safe sprd_ddr_dvfs ops (1333/1600 MHz LPDDR4X pre-emption active)\n");
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_register_ddr_ops);

void pulsecore_pulsegpu_unregister_ddr_ops(void)
{
	atomic_set(&pgpu_ddr_want_tier, PGPU_DDR_AUTO);
	flush_work(&pgpu_ddr_work);

	mutex_lock(&pgpu_ddr_lock);
	if (pgpu_ddr_syms_ready) {
		int cur = atomic_read(&pgpu_ddr_cur_tier);

		if (cur == PGPU_DDR_TOP && pgpu_ddr_exit_fn)
			pgpu_ddr_exit_fn((char *)"top");
		else if (cur == PGPU_DDR_HIGH && pgpu_ddr_exit_fn)
			pgpu_ddr_exit_fn((char *)"boost");
		atomic_set(&pgpu_ddr_cur_tier, PGPU_DDR_AUTO);
		pgpu_ddr_req_fn = NULL;
		pgpu_ddr_exit_fn = NULL;
		pgpu_ddr_syms_ready = false;
	}
	mutex_unlock(&pgpu_ddr_lock);
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_unregister_ddr_ops);

static void pgpu_ddr_work_fn(struct work_struct *work)
{
	int want, cur, err;

	mutex_lock(&pgpu_ddr_lock);
	want = atomic_read(&pgpu_ddr_want_tier);
	cur = atomic_read(&pgpu_ddr_cur_tier);

	if (want == cur) {
		mutex_unlock(&pgpu_ddr_lock);
		return;
	}

	if (!pgpu_ddr_syms_ready || !pgpu_ddr_req_fn || !pgpu_ddr_exit_fn) {
		mutex_unlock(&pgpu_ddr_lock);
		return;
	}

	/*
	 * Vote-before-unvote transitions prevent momentary DDR drops back to
	 * 768 MHz during 1333 <-> 1600 MHz switches and keep refcounts exact.
	 */
	if (want == PGPU_DDR_TOP) {
		err = pgpu_ddr_req_fn((char *)"top");
		if (!err) {
			if (cur == PGPU_DDR_HIGH)
				pgpu_ddr_exit_fn((char *)"boost");
			atomic_set(&pgpu_ddr_cur_tier, PGPU_DDR_TOP);
			pgpu_ddr_votes_top++;
		}
	} else if (want == PGPU_DDR_HIGH) {
		err = pgpu_ddr_req_fn((char *)"boost");
		if (!err) {
			if (cur == PGPU_DDR_TOP)
				pgpu_ddr_exit_fn((char *)"top");
			atomic_set(&pgpu_ddr_cur_tier, PGPU_DDR_HIGH);
			pgpu_ddr_votes_hi++;
		}
	} else {
		if (cur == PGPU_DDR_TOP)
			pgpu_ddr_exit_fn((char *)"top");
		else if (cur == PGPU_DDR_HIGH)
			pgpu_ddr_exit_fn((char *)"boost");
		atomic_set(&pgpu_ddr_cur_tier, PGPU_DDR_AUTO);
	}
	mutex_unlock(&pgpu_ddr_lock);
}

static void pgpu_ddr_request_tier(int want_tier)
{
	if (want_tier != atomic_read(&pgpu_ddr_want_tier) ||
	    want_tier != atomic_read(&pgpu_ddr_cur_tier)) {
		atomic_set(&pgpu_ddr_want_tier, want_tier);
		schedule_work(&pgpu_ddr_work);
	}
}

static void pgpu_ddr_release_sync(bool put_syms)
{
	atomic_set(&pgpu_ddr_want_tier, PGPU_DDR_AUTO);
	schedule_work(&pgpu_ddr_work);
	flush_work(&pgpu_ddr_work);

	if (put_syms) {
		mutex_lock(&pgpu_ddr_lock);
		pgpu_ddr_req_fn = NULL;
		pgpu_ddr_exit_fn = NULL;
		pgpu_ddr_syms_ready = false;
		mutex_unlock(&pgpu_ddr_lock);
	}
}

static struct pgpu_slot *pgpu_find_or_alloc_slot(struct devfreq *df)
{
	unsigned long flags;
	unsigned int i;
	struct pgpu_slot *empty = NULL;

	spin_lock_irqsave(&pgpu_slots_lock, flags);
	for (i = 0; i < PGPU_MAX_DEVS; i++) {
		if (pgpu_slots[i].df == df) {
			spin_unlock_irqrestore(&pgpu_slots_lock, flags);
			return &pgpu_slots[i];
		}
		if (!empty && !pgpu_slots[i].df)
			empty = &pgpu_slots[i];
	}
	if (empty) {
		empty->prev_busy_pct = 0;
		empty->ema_busy_x16 = 0;
		empty->hold_until_jiffies = jiffies;
		empty->held_freq = 0;
		empty->gpu_bound_streak = 0;
		empty->df = df;
	}
	spin_unlock_irqrestore(&pgpu_slots_lock, flags);
	return empty;
}

static void pgpu_release_slot(struct devfreq *df)
{
	unsigned long flags;
	unsigned int i;
	bool is_gpu = df && df->scaling_max_freq >= PGPU_DDR_MIN_GPU_HZ;

	spin_lock_irqsave(&pgpu_slots_lock, flags);
	for (i = 0; i < PGPU_MAX_DEVS; i++) {
		if (pgpu_slots[i].df == df) {
			pgpu_slots[i].df = NULL;
			pgpu_slots[i].prev_busy_pct = 0;
			pgpu_slots[i].ema_busy_x16 = 0;
			pgpu_slots[i].held_freq = 0;
			pgpu_slots[i].gpu_bound_streak = 0;
			break;
		}
	}
	spin_unlock_irqrestore(&pgpu_slots_lock, flags);

	if (is_gpu) {
		atomic_set(&pgpu_gpu_bound, 0);
		atomic_set(&pgpu_load_pct, 0);
		atomic_set(&pgpu_feas_pressure, 0);
	}
}

static unsigned long pgpu_interactive_floor(struct devfreq *df,
					    unsigned int floor_pct,
					    unsigned int budget)
{
	unsigned long min_f, max_f, span;
	unsigned int eff_pct;

	if (!floor_pct || !budget)
		return 0;

	eff_pct = (floor_pct * budget) >> 10;
	if (!eff_pct)
		return 0;
	if (eff_pct > 95)
		eff_pct = 95;

	min_f = df->scaling_min_freq;
	max_f = df->scaling_max_freq;
	if (!max_f || max_f <= min_f || max_f >= (ULONG_MAX / 100UL))
		return 0;

	span = max_f - min_f;
	return min_f + (span * eff_pct) / 100UL;
}

static int devfreq_pulsegpu_func(struct devfreq *df, unsigned long *freq)
{
	struct devfreq_dev_status *stat;
	struct pulsecore_gpu_params cfg;
	struct pgpu_slot *slot;
	unsigned int busy_pct, smooth_busy, eff_busy, up_th, down_diff, budget;
	unsigned int disp_hz;
	unsigned long target, floor_f = 0;
	bool is_gpu = (df->scaling_max_freq >= PGPU_DDR_MIN_GPU_HZ);
	bool screen_on = pulsecore_screen_is_on();
	bool interactive, vblank_active, display_scanning;
	int err;

	err = devfreq_update_stats(df);
	if (err)
		return err;

	this_cpu_inc(pgpu_stat_polls);
	stat = &df->last_status;
	slot = pgpu_find_or_alloc_slot(df);

	pulsecore_get_gpu_params(&cfg);
	if (READ_ONCE(upthreshold_override))
		cfg.upthreshold = READ_ONCE(upthreshold_override);
	if (READ_ONCE(downdiff_override))
		cfg.downdiff = READ_ONCE(downdiff_override);
	if (READ_ONCE(slope_gain_override))
		cfg.slope_gain = min(READ_ONCE(slope_gain_override), 256U);
	if (READ_ONCE(hold_ms_override))
		cfg.hold_ms = min(READ_ONCE(hold_ms_override), 300U);
	if (READ_ONCE(floor_pct_override))
		cfg.floor_pct = min(READ_ONCE(floor_pct_override), 95U);

	budget = min(pulsecore_thermflow_headroom(),
		     pulsecore_guard_boost_scale());

	up_th = clamp(cfg.upthreshold, 40U, 95U);
	down_diff = clamp(cfg.downdiff, 5U, 30U);
	if (down_diff >= up_th)
		down_diff = up_th / 4;

	/* Relax GPU aggression smoothly when thermally or stability constrained. */
	if (budget < 1024U) {
		unsigned int relax = ((92U - min(up_th, 92U)) *
				      (1024U - budget)) >> 10;

		up_th = min(up_th + relax, 95U);
	}

	/*
	 * FrameRateSense (PulseSync-X): tighten GPU ramp by 6% when hardware
	 * DRM VBlank reports >= 75 Hz (11.1 ms 90 Hz frame budget) and thermal
	 * headroom is healthy; keep stock threshold at 60 Hz for battery/thermals.
	 */
	disp_hz = pulsecore_framepulse_display_hz();
	vblank_active = pulsecore_framepulse_vblank_active();
	display_scanning = screen_on && ((disp_hz > 0) ? vblank_active : true);
	if (screen_on && vblank_active && disp_hz >= PGPU_HIGH_HZ_THRESH && budget >= 512U) {
		up_th = (up_th > 40U + PGPU_HIGH_HZ_UP_DELTA) ?
			(up_th - PGPU_HIGH_HZ_UP_DELTA) : 40U;
	}

	/*
	 * When Mali resets counters between polls (total_time == 0), hold the
	 * current frequency (or min_freq if uninitialized) instead of slamming
	 * DEVFREQ_MAX_FREQ, preventing 40 Hz 384<->650 MHz voltage ping-pong.
	 */
	if (stat->total_time == 0) {
		if (slot) {
			slot->gpu_bound_streak = 0;
			if (!screen_on)
				slot->held_freq = 0;
		}
		if (is_gpu) {
			atomic_set(&pgpu_gpu_bound, 0);
			atomic_set(&pgpu_load_pct, 0);
			atomic_set(&pgpu_feas_pressure, 0);
			pulsecore_game_note_sample(0, 0,
						   pulsecore_framepulse_3d_recent());
			if (!screen_on || !display_scanning)
				pgpu_ddr_request_tier(PGPU_DDR_AUTO);
		}
		*freq = stat->current_frequency ? stat->current_frequency :
						  df->scaling_min_freq;
		return 0;
	}
	if (stat->current_frequency == 0) {
		*freq = df->scaling_min_freq ? df->scaling_min_freq : DEVFREQ_MAX_FREQ;
		return 0;
	}

	if (stat->busy_time >= (1UL << 24) || stat->total_time >= (1UL << 24)) {
		stat->busy_time >>= 7;
		stat->total_time >>= 7;
	}
	if (stat->total_time == 0) {
		*freq = stat->current_frequency;
		return 0;
	}

	busy_pct = (unsigned int)min_t(unsigned long,
				       (stat->busy_time * 100UL) / stat->total_time,
				       100UL);
	smooth_busy = busy_pct;

	/*
	 * 1. FrameSmooth asymmetric EMA:
	 *    - Rising load: instant attack (zero ramp delay on heavy frames).
	 *    - Falling load: 3/4 decay bridges VSync gaps cleanly without
	 *      locking max clocks when the GPU actually goes idle.
	 */
	if (slot) {
		unsigned int cur_x16 = busy_pct << 4;

		if (cur_x16 >= slot->ema_busy_x16)
			slot->ema_busy_x16 = cur_x16;
		else
			slot->ema_busy_x16 = (slot->ema_busy_x16 * 3U + cur_x16) >> 2;
		smooth_busy = (slot->ema_busy_x16 + 8U) >> 4;
	}
	eff_busy = smooth_busy;

	/* 2. FrameLead: predictive GPU load derivative boost on rising surges. */
	if (slot && cfg.slope_gain && budget > 0 &&
	    busy_pct >= slot->prev_busy_pct + PGPU_LEAD_MIN_DELTA) {
		unsigned int delta = busy_pct - slot->prev_busy_pct;
		unsigned int lead = (delta * cfg.slope_gain) >> 8;

		lead = (lead * budget) >> 10;
		if (lead > 30U)
			lead = 30U;
		if (lead) {
			unsigned int led = min(busy_pct + lead, 100U);

			if (led > eff_busy)
				eff_busy = led;
			this_cpu_inc(pgpu_stat_leads);
		}
	}
	if (slot) {
		unsigned int freq_pct = 0;
		unsigned int feas = 0;

		slot->prev_busy_pct = busy_pct;

		if (is_gpu) {
			atomic_set(&pgpu_load_pct, smooth_busy);

			/*
			 * Full FEAS GPU-Sync (20 ms source-built Mali-G57 polling):
			 * compute continuous GPU power/saturation pressure (0..256)
			 * from (smooth_busy * freq_pct) so PulseGov shares thermal
			 * headroom smoothly across CPU clusters & 850 MHz GPU.
			 */
			if (df->scaling_max_freq > 0) {
				freq_pct = (unsigned int)min_t(unsigned long,
					(stat->current_frequency * 100UL) / df->scaling_max_freq,
					100UL);
				if (smooth_busy >= PGPU_FEAS_BUSY_MIN && freq_pct >= 65U) {
					unsigned int prod = (smooth_busy * freq_pct) / 100U;

					if (prod > 35U)
						feas = min(((prod - 35U) * 256U) / 55U, 256U);
				}
			}
			atomic_set(&pgpu_feas_pressure, feas);

			/*
			 * Sustained GPU-bound state (>= 90% max OPP and >= 85% smoothed
			 * busy for >= 80 ms), with clean < 75% exit hysteresis for BusPulse.
			 */
			if (freq_pct >= 90U && smooth_busy >= PGPU_BOUND_BUSY_HI) {
				if (slot->gpu_bound_streak < PGPU_BOUND_STREAK)
					slot->gpu_bound_streak++;
				if (slot->gpu_bound_streak >= PGPU_BOUND_STREAK)
					atomic_set(&pgpu_gpu_bound, 1);
			} else if (smooth_busy < PGPU_BOUND_BUSY_LO ||
				   (freq_pct < 80U && smooth_busy < PGPU_BOUND_BUSY_HI)) {
				slot->gpu_bound_streak = 0;
				atomic_set(&pgpu_gpu_bound, 0);
			}

			pulsecore_game_note_sample(smooth_busy, feas,
						   pulsecore_framepulse_3d_recent());
		}
	}

	/*
	 * 3. Target frequency calculation with proportional mid-OPP step-up
	 *    for moderate load and instant 850 MHz (DEVFREQ_MAX_FREQ) snap on
	 *    heavy/3D bursts.
	 */
	{
		unsigned int snap_th = max(up_th, min(up_th + 16U, 88U));

		if (eff_busy >= snap_th) {
			target = DEVFREQ_MAX_FREQ;
		} else if (eff_busy >= up_th) {
			unsigned int denom = max(up_th - down_diff, 20U);
			unsigned long prop = (unsigned long)div_u64(
				(u64)eff_busy * (u64)stat->current_frequency,
				denom);
			unsigned long step = stat->current_frequency +
					     (stat->current_frequency >> 2);

			target = max(prop, step);
		} else if (eff_busy >= up_th - down_diff) {
			target = stat->current_frequency;
		} else {
			unsigned long long a = (unsigned long long)eff_busy *
					       (unsigned long long)stat->current_frequency;
			unsigned int denom = max(up_th - (down_diff / 2U), 20U);

			target = (unsigned long)div_u64(a, denom);
		}
	}

	/* 4. Interactive FramePulse / LaunchPulse / Sustained Gaming floor. */
	interactive = screen_on &&
		      (pulsecore_framepulse_boost_active() ||
		       pulsecore_framepulse_launch_active() ||
		       ((pulsecore_profile() == PC_PROFILE_GAMING ||
			 pulsecore_profile() == PC_PROFILE_PERFORMANCE ||
			 pulsecore_game_is_active()) &&
			smooth_busy >= PGPU_GAME_FLOOR_BUSY));
	if (interactive) {
		floor_f = pgpu_interactive_floor(df, cfg.floor_pct, budget);
		if (floor_f && target < floor_f) {
			target = floor_f;
			this_cpu_inc(pgpu_stat_boosts);
		}
	}

	/*
	 * 5. FrameLock: anti-yo-yo hold on genuine upward steps or >= up_th
	 *    demand. Never self-re-arms on deadband holds, releases early on
	 *    static screens, and clears immediately on screen-off (SleepPulse).
	 */
	if (slot && screen_on && cfg.hold_ms && budget >= 512U &&
	    (display_scanning || interactive || smooth_busy >= PGPU_GAME_FLOOR_BUSY)) {
		unsigned long now = jiffies;
		unsigned long hold_j = msecs_to_jiffies(cfg.hold_ms);
		unsigned long resolved_target =
			(target == DEVFREQ_MAX_FREQ && df->scaling_max_freq) ?
			df->scaling_max_freq : target;

		if (resolved_target > stat->current_frequency ||
		    (eff_busy >= up_th && resolved_target > df->scaling_min_freq)) {
			slot->held_freq = resolved_target;
			slot->hold_until_jiffies = now + hold_j;
		} else if (slot->held_freq) {
			if (time_before(now, slot->hold_until_jiffies)) {
				if (target < slot->held_freq)
					target = slot->held_freq;
			} else {
				slot->held_freq = 0;
			}
		}
	} else if (slot) {
		slot->held_freq = 0;
	}

	/*
	 * 6. BusPulse (PulseSync-X): cross-domain GPU -> LPDDR4X bandwidth
	 *    pre-emption. Eliminates the 768 MHz stall on 90 Hz/GPU bursts and
	 *    unlocks the dormant 1600 MHz (0xBACD) LPDDR4X-3200 OPP strictly
	 *    during thermally-safe GPU-bound saturation.
	 */
	if (is_gpu) {
		int cur_tier = atomic_read(&pgpu_ddr_cur_tier);
		int want_tier = PGPU_DDR_AUTO;
		bool gpu_bound = atomic_read(&pgpu_gpu_bound) != 0;

		if (screen_on && pulsecore_enabled() && READ_ONCE(buspulse_enable) &&
		    pulsecore_profile() != PC_PROFILE_BATTERY &&
		    budget >= 512U && display_scanning) {
			if ((gpu_bound && budget >= 640U) ||
			    (cur_tier == PGPU_DDR_TOP && smooth_busy >= 70U &&
			     budget >= 576U)) {
				want_tier = PGPU_DDR_TOP;
			} else if (eff_busy >= 55U ||
				   (disp_hz >= PGPU_HIGH_HZ_THRESH &&
				    interactive && eff_busy >= 30U) ||
				   (cur_tier >= PGPU_DDR_HIGH &&
				    (smooth_busy >= 30U ||
				     (interactive && smooth_busy >= 15U)))) {
				want_tier = PGPU_DDR_HIGH;
			}
		}
		pgpu_ddr_request_tier(want_tier);
	}

	*freq = target;
	return 0;
}

static int devfreq_pulsegpu_handler(struct devfreq *devfreq,
				    unsigned int event, void *data)
{
	switch (event) {
	case DEVFREQ_GOV_START:
		pgpu_find_or_alloc_slot(devfreq);
		atomic_inc(&pgpu_active_devs);
		devfreq_monitor_start(devfreq);
		break;
	case DEVFREQ_GOV_STOP:
		devfreq_monitor_stop(devfreq);
		pgpu_release_slot(devfreq);
		if (atomic_dec_and_test(&pgpu_active_devs))
			pgpu_ddr_release_sync(false);
		break;
	case DEVFREQ_GOV_UPDATE_INTERVAL:
		devfreq_update_interval(devfreq, (unsigned int *)data);
		break;
	case DEVFREQ_GOV_SUSPEND:
		if (devfreq->scaling_max_freq >= PGPU_DDR_MIN_GPU_HZ)
			pgpu_ddr_request_tier(PGPU_DDR_AUTO);
		devfreq_monitor_suspend(devfreq);
		break;
	case DEVFREQ_GOV_RESUME:
		devfreq_monitor_resume(devfreq);
		break;
	default:
		break;
	}
	return 0;
}

bool pulsecore_pulsegpu_is_gpu_bound(void)
{
	return atomic_read(&pgpu_active_devs) > 0 &&
	       atomic_read(&pgpu_gpu_bound) != 0;
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_is_gpu_bound);

unsigned int pulsecore_pulsegpu_load_pct(void)
{
	if (atomic_read(&pgpu_active_devs) <= 0)
		return 0;
	return (unsigned int)atomic_read(&pgpu_load_pct);
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_load_pct);

unsigned int pulsecore_pulsegpu_feas_pressure(void)
{
	if (atomic_read(&pgpu_active_devs) <= 0)
		return 0;
	return (unsigned int)atomic_read(&pgpu_feas_pressure);
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_feas_pressure);

int pulsecore_pulsegpu_telemetry(char *buf, size_t size)
{
	unsigned long polls = 0, boosts = 0, leads = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		polls += per_cpu(pgpu_stat_polls, cpu);
		boosts += per_cpu(pgpu_stat_boosts, cpu);
		leads += per_cpu(pgpu_stat_leads, cpu);
	}

	return scnprintf(buf, size,
			 "pgpu_devs=%d\npgpu_gpu_bound=%d\npgpu_load_pct=%d\npgpu_feas_pressure=%u\npgpu_polls=%lu\npgpu_boosts=%lu\npgpu_leads=%lu\npgpu_disp_hz=%u\npgpu_ddr_tier=%d\npgpu_ddr_votes_hi=%lu\npgpu_ddr_votes_top=%lu\n",
			 atomic_read(&pgpu_active_devs),
			 pulsecore_pulsegpu_is_gpu_bound() ? 1 : 0,
			 atomic_read(&pgpu_load_pct),
			 pulsecore_pulsegpu_feas_pressure(),
			 polls, boosts, leads,
			 pulsecore_framepulse_display_hz(),
			 atomic_read(&pgpu_ddr_cur_tier),
			 READ_ONCE(pgpu_ddr_votes_hi),
			 READ_ONCE(pgpu_ddr_votes_top));
}
EXPORT_SYMBOL_GPL(pulsecore_pulsegpu_telemetry);

static struct devfreq_governor devfreq_pulsegpu = {
	.name		= "pulsegpu",
	.attrs		= DEVFREQ_GOV_ATTR_POLLING_INTERVAL
			| DEVFREQ_GOV_ATTR_TIMER,
	.get_target_freq = devfreq_pulsegpu_func,
	.event_handler	= devfreq_pulsegpu_handler,
};

static int __init devfreq_pulsegpu_init(void)
{
	return devfreq_add_governor(&devfreq_pulsegpu);
}
subsys_initcall(devfreq_pulsegpu_init);

static void __exit devfreq_pulsegpu_exit(void)
{
	int ret;

	pgpu_ddr_release_sync(true);
	ret = devfreq_remove_governor(&devfreq_pulsegpu);

	if (ret)
		pr_err("failed to remove pulsegpu governor: %d\n", ret);
}
module_exit(devfreq_pulsegpu_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("PulseGPU closed-loop devfreq GPU governor");
