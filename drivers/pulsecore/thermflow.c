/* SPDX-License-Identifier: GPL-2.0 */
/*
 * ThermFlow + DualTherm + ThermalPredict (v2.0.0):
 * - Continuous thermal charge-current ramp, SOC cap with true hysteresis, and
 *   unified hardware charge-bypass (governed strictly by Li-ion battery temp,
 *   manual bypass, or gaming/performance cap; never auto-triggered by GamePulse).
 * - Compatible with M5A dual-charger (bq2560x + eta6937) and Infinix single-IC
 *   (aw32257 / sc76930) power supplies with relaxed screen-off deferrable polling.
 * - Dual-Zone Silicon Fusion: asynchronously monitors battery AND BOTH SoC
 *   ("soc-thmzone") + GPU ("gpu-thmzone") dies, taking max(soc_mc, gpu_mc)
 *   and exporting pulsecore_thermflow_gpu_temp_mc() for Mali GPU OC thermal guard.
 * - ThermalPredict: battery & silicon heating-slope derivatives glide CPU/GPU
 *   boost headroom smoothly ahead of Unisoc IPA's 70/85 C passive trips.
 *
 * Locking safety:
 *   pulsecore_thermflow_filter_prop() runs inside power_supply_set_property(),
 *   where callers may already hold charger/battery driver mutexes. Therefore
 *   filter_prop() is 100% LOCK-FREE and NEVER calls get_property() or
 *   power_supply_get_by_name() synchronously.
 */
#define pr_fmt(fmt) "thermflow: " fmt

#include <linux/module.h>
#include <linux/power_supply.h>
#include <linux/thermal.h>
#include <linux/notifier.h>
#include <linux/workqueue.h>
#include <linux/jiffies.h>
#include <linux/atomic.h>
#include <linux/sysfs.h>
#include <linux/string.h>
#include <linux/math64.h>
#include "pulsecore_internal.h"

/* Battery thermal decision points, in millidegrees C (signed for cold temps). */
static int temp_ramp_start_mc		= 35000;	/* 35.0 C: begin linear ramp */
static int temp_throttle_mc		= 41000;	/* 41.0 C: throttle floor */
static int temp_cutoff_mc		= 45000;	/* 45.0 C: overtemp cutoff */
static unsigned int hysteresis_mc	= 2000;		/*  2.0 C: recovery margin */

/* SoC/GPU die headroom decision points (ahead of Unisoc 70/85 C IPA trips). */
static int soc_ramp_start_mc		= 61000;	/* 61.0 C (+6 C gaming = 67 C) */
static int soc_throttle_mc		= 70000;	/* 70.0 C (+6 C gaming = 76 C) */
static int soc_cutoff_mc		= 77000;	/* 77.0 C (+6 C gaming = 83 C) */

static unsigned int max_current_ua	= 2000000;
static unsigned int throttle_current_ua	= 1100000;
static unsigned int bypass_current_ua	= 2000000;	/* USB sys-power limit in bypass */
static unsigned int cutoff_input_ua	= 500000;	/* minimal USB trickle in cutoff */
static unsigned int charge_cap_pct	= 80;
static unsigned int charge_resume_pct	= 76;

static atomic_t tf_enabled		= ATOMIC_INIT(1);
static atomic_t tf_bypass_req		= ATOMIC_INIT(0);	/* manual immediate bypass */
static atomic_t tf_charge_cap_en	= ATOMIC_INIT(0);	/* profile/user SOC cap enable */
static atomic_t tf_hw_bypass_en		= ATOMIC_INIT(0);	/* profile bypass-at-cap enable */
static atomic_t tf_gsi_resilient	= ATOMIC_INIT(1);
static atomic_t tf_active_wq		= ATOMIC_INIT(0);

/* Cached battery telemetry updated asynchronously outside psy locks. */
static atomic_t tf_metrics_valid	= ATOMIC_INIT(0);
static atomic_t tf_state_temp_mc	= ATOMIC_INIT(25000);
static atomic_t tf_peak_temp_mc		= ATOMIC_INIT(0);
static atomic_t tf_temp_rate_mc		= ATOMIC_INIT(0); /* mC per 10s */
static atomic_t tf_state_soc		= ATOMIC_INIT(50);
static atomic_t tf_is_charging		= ATOMIC_INIT(0);
static atomic_t tf_state_current	= ATOMIC_INIT(0);
static atomic_t tf_state_active		= ATOMIC_INIT(0);
static atomic64_t tf_clamped_writes	= ATOMIC64_INIT(0);
static atomic_long_t tf_last_poll_jiffies = ATOMIC_LONG_INIT(0);
static int tf_prev_temp_mc		= 25000;
static unsigned long tf_prev_temp_jiffies;

/* Cached SoC + GPU die telemetry (Dual-Zone DualTherm). */
static atomic_t tf_soc_valid		= ATOMIC_INIT(0);
static atomic_t tf_soc_temp_mc		= ATOMIC_INIT(35000);
static atomic_t tf_soc_peak_mc		= ATOMIC_INIT(0);
static atomic_t tf_soc_rate_mc		= ATOMIC_INIT(0); /* mC per 10s */
static atomic_t tf_gpu_valid		= ATOMIC_INIT(0);
static atomic_t tf_gpu_temp_mc		= ATOMIC_INIT(0);
static int tf_prev_soc_mc		= 35000;
static unsigned long tf_prev_soc_jiffies;
#ifdef CONFIG_THERMAL
static struct thermal_zone_device *tf_soc_tz;
static struct thermal_zone_device *tf_gpu_tz;
#endif

enum tf_state {
	TF_STATE_CHARGE = 0,	/* full max_current_ua */
	TF_STATE_RAMP,		/* linear ramp max -> throttle */
	TF_STATE_THROTTLE,	/* throttle floor */
	TF_STATE_CAP_HOLD,	/* SOC cap hysteresis hold (0 uA battery) */
	TF_STATE_BYPASS,	/* hardware charge-bypass (0 uA batt, USB powers sys) */
	TF_STATE_CUTOFF,	/* overtemp cutoff with thermal hysteresis */
	TF_STATE_MAX,
};

static const char * const tf_state_names[TF_STATE_MAX] = {
	"charge", "ramp", "throttle", "cap_hold", "bypass", "cutoff",
};

static int tf_evaluate(int temp_mc, unsigned int battery_soc_pct,
		       enum tf_state *out_state);

static void tf_refresh_state_now(void)
{
	enum tf_state st;

	if (!atomic_read(&tf_enabled)) {
		pulsecore_hw_bypass_sync(atomic_read(&tf_bypass_req) != 0);
		return;
	}

	if (!atomic_read(&tf_metrics_valid)) {
		bool want_bypass = atomic_read(&tf_bypass_req) != 0;

		pulsecore_hw_bypass_sync(want_bypass);
		return;
	}
	tf_evaluate(atomic_read(&tf_state_temp_mc),
		    (unsigned int)clamp(atomic_read(&tf_state_soc), 0, 100),
		    &st);
}

void pulsecore_thermflow_set_external_bypass(bool enable)
{
	atomic_set(&tf_bypass_req, enable ? 1 : 0);
	tf_refresh_state_now();
}

int pulsecore_thermflow_gpu_temp_mc(void)
{
	return atomic_read(&tf_gpu_valid) ? atomic_read(&tf_gpu_temp_mc) : 0;
}
EXPORT_SYMBOL_GPL(pulsecore_thermflow_gpu_temp_mc);

static void tf_apply_profile(const struct pc_profile_data *cfg)
{
	WRITE_ONCE(max_current_ua, cfg->tf_max_current_ua);
	WRITE_ONCE(throttle_current_ua, cfg->tf_throttle_current_ua);
	WRITE_ONCE(bypass_current_ua, cfg->tf_bypass_current_ua);
	atomic_set(&tf_charge_cap_en, cfg->tf_charge_cap ? 1 : 0);
	atomic_set(&tf_hw_bypass_en, cfg->tf_hw_bypass ? 1 : 0);
	tf_refresh_state_now();
}

static void tf_record_temp_mc(int temp_mc)
{
	unsigned long now = jiffies;
	unsigned long dt_ms;
	int old;

	if (atomic_read(&tf_metrics_valid) && tf_prev_temp_jiffies) {
		dt_ms = jiffies_to_msecs(now - tf_prev_temp_jiffies);
		if (dt_ms >= 2000UL && dt_ms <= 60000UL) {
			s64 rate = div64_s64((s64)(temp_mc - tf_prev_temp_mc) *
					     10000LL, (s64)dt_ms);

			atomic_set(&tf_temp_rate_mc,
				   (int)clamp_t(s64, rate, -10000LL, 10000LL));
		}
	}
	tf_prev_temp_mc = temp_mc;
	tf_prev_temp_jiffies = now;

	atomic_set(&tf_state_temp_mc, temp_mc);
	do {
		old = atomic_read(&tf_peak_temp_mc);
		if (temp_mc <= old)
			break;
	} while (atomic_cmpxchg(&tf_peak_temp_mc, old, temp_mc) != old);
}

#ifdef CONFIG_THERMAL
static void tf_record_soc_temp_mc(int soc_mc)
{
	unsigned long now = jiffies;
	unsigned long dt_ms;
	int old;

	if (atomic_read(&tf_soc_valid) && tf_prev_soc_jiffies) {
		dt_ms = jiffies_to_msecs(now - tf_prev_soc_jiffies);
		if (dt_ms >= 2000UL && dt_ms <= 60000UL) {
			s64 rate = div64_s64((s64)(soc_mc - tf_prev_soc_mc) *
					     10000LL, (s64)dt_ms);

			atomic_set(&tf_soc_rate_mc,
				   (int)clamp_t(s64, rate, -15000LL, 15000LL));
		}
	}
	tf_prev_soc_mc = soc_mc;
	tf_prev_soc_jiffies = now;

	atomic_set(&tf_soc_temp_mc, soc_mc);
	atomic_set(&tf_soc_valid, 1);
	do {
		old = atomic_read(&tf_soc_peak_mc);
		if (soc_mc <= old)
			break;
	} while (atomic_cmpxchg(&tf_soc_peak_mc, old, soc_mc) != old);
}
#endif

static void tf_poll_work_fn(struct work_struct *work);
static DECLARE_DEFERRABLE_WORK(tf_poll_dwork, tf_poll_work_fn);

/*
 * Asynchronous deferrable worker: safely queries battery power supplies AND
 * SoC thermal zone in process context, completely decoupled from psy locks.
 * Being deferrable, it never wakes idle CPUs during deep sleep.
 */
static void tf_poll_work_fn(struct work_struct *work)
{
	static const char * const sources[] = {
		"battery", "sc27xx-fgu", "bms",
	};
#ifdef CONFIG_THERMAL
	static const char * const soc_tz_names[] = {
		"soc-thmzone", "cpu-thermal",
	};
	int soc_mc = 0, gpu_mc = 0;
	bool have_soc = false, have_gpu = false;
#endif
	bool got_temp = false, got_soc = false, got_status = false;
	bool charging = false;
	int temp_decidegc = 250;
	int soc_pct = 50;
	unsigned long poll_delay;
	int i;

	for (i = 0; i < ARRAY_SIZE(sources) && (!got_temp || !got_soc || !got_status); i++) {
		struct power_supply *src = power_supply_get_by_name(sources[i]);
		union power_supply_propval v;

		if (!src)
			continue;

		if (!got_temp) {
			v.intval = 0;
			if (!power_supply_get_property(src, POWER_SUPPLY_PROP_TEMP, &v) &&
			    v.intval > -400 && v.intval < 1200) {
				temp_decidegc = v.intval;
				got_temp = true;
			}
		}

		if (!got_soc) {
			/* Zero-init v.intval so sc27xx-fgu never sees CM_* sentinels. */
			v.intval = 0;
			if (!power_supply_get_property(src, POWER_SUPPLY_PROP_CAPACITY, &v)) {
				int cap = v.intval;

				/* Unisoc sc27xx-fgu reports tenths of a percent (0..1000). */
				if (!strcmp(sources[i], "sc27xx-fgu") || cap > 100)
					cap = DIV_ROUND_CLOSEST(cap, 10);
				soc_pct = clamp(cap, 0, 100);
				got_soc = true;
			}
		}

		if (!got_status) {
			v.intval = 0;
			if (!power_supply_get_property(src, POWER_SUPPLY_PROP_STATUS, &v)) {
				charging = (v.intval == POWER_SUPPLY_STATUS_CHARGING ||
					    v.intval == POWER_SUPPLY_STATUS_FULL);
				got_status = true;
			}
		}

		power_supply_put(src);
	}

	if (got_status)
		atomic_set(&tf_is_charging, charging ? 1 : 0);
	if (got_temp)
		tf_record_temp_mc(temp_decidegc * 100);
	if (got_soc)
		atomic_set(&tf_state_soc, soc_pct);
	if (got_temp || got_soc) {
		atomic_set(&tf_metrics_valid, 1);
		tf_refresh_state_now();
	}

#ifdef CONFIG_THERMAL
	/* Relax die thermal zone reads during screen-off idle discharge. */
	if (pulsecore_screen_is_on() || atomic_read(&tf_is_charging)) {
		if (!tf_soc_tz) {
			for (i = 0; i < ARRAY_SIZE(soc_tz_names); i++) {
				struct thermal_zone_device *tz =
					thermal_zone_get_zone_by_name(soc_tz_names[i]);

				if (!IS_ERR_OR_NULL(tz)) {
					tf_soc_tz = tz;
					break;
				}
			}
		}
		if (!tf_gpu_tz) {
			struct thermal_zone_device *tz =
				thermal_zone_get_zone_by_name("gpu-thmzone");

			if (!IS_ERR_OR_NULL(tz))
				tf_gpu_tz = tz;
		}
		if (tf_soc_tz && !thermal_zone_get_temp(tf_soc_tz, &soc_mc) &&
		    soc_mc > -40000 && soc_mc < 130000)
			have_soc = true;
		if (tf_gpu_tz && !thermal_zone_get_temp(tf_gpu_tz, &gpu_mc) &&
		    gpu_mc > -40000 && gpu_mc < 130000) {
			atomic_set(&tf_gpu_temp_mc, gpu_mc);
			atomic_set(&tf_gpu_valid, 1);
			have_gpu = true;
		}
		if (have_soc && have_gpu)
			tf_record_soc_temp_mc(max(soc_mc, gpu_mc));
		else if (have_soc)
			tf_record_soc_temp_mc(soc_mc);
		else if (have_gpu)
			tf_record_soc_temp_mc(gpu_mc);
	}
#endif

	if (pulsecore_screen_is_on())
		poll_delay = 4 * HZ;
	else if (atomic_read(&tf_is_charging))
		poll_delay = 10 * HZ;
	else
		poll_delay = 30 * HZ;

	atomic_long_set(&tf_last_poll_jiffies, (long)jiffies);
	if (atomic_read(&tf_active_wq))
		queue_delayed_work(system_power_efficient_wq, &tf_poll_dwork,
				   poll_delay);
}

void pulsecore_thermflow_on_screen_state(bool on)
{
	if (!atomic_read(&tf_active_wq))
		return;

	if (on) {
		mod_delayed_work(system_power_efficient_wq, &tf_poll_dwork, 0);
	} else {
		unsigned long delay = atomic_read(&tf_is_charging) ?
				      (10 * HZ) : (30 * HZ);

		mod_delayed_work(system_power_efficient_wq, &tf_poll_dwork,
				 delay);
	}
}

static void tf_schedule_refresh(unsigned long min_interval_jiffies)
{
	unsigned long now = jiffies;
	unsigned long last = (unsigned long)atomic_long_read(&tf_last_poll_jiffies);

	if (!atomic_read(&tf_active_wq))
		return;

	if (time_after_eq(now, last + min_interval_jiffies) &&
	    atomic_long_cmpxchg(&tf_last_poll_jiffies, (long)last,
				(long)now) == (long)last)
		mod_delayed_work(system_power_efficient_wq, &tf_poll_dwork, 0);
}

static int tf_psy_notifier_cb(struct notifier_block *nb,
			      unsigned long event, void *data)
{
	struct power_supply *psy = data;
	const char *name;
	unsigned long min_int;

	if (event != PSY_EVENT_PROP_CHANGED || !psy || !psy->desc ||
	    !psy->desc->name)
		return NOTIFY_OK;

	name = psy->desc->name;
	if (!strcmp(name, "battery") ||
	    !strcmp(name, "sc27xx-fgu") ||
	    !strcmp(name, "bms") ||
	    !strncmp(name, "eta6937", 7) ||
	    !strncmp(name, "bq2560x", 7) ||
	    !strncmp(name, "aw32257", 7) ||
	    !strncmp(name, "sc76930", 7)) {
		if (pulsecore_screen_is_on())
			min_int = HZ;
		else if (atomic_read(&tf_is_charging))
			min_int = 5 * HZ;
		else
			min_int = 15 * HZ;
		tf_schedule_refresh(min_int);
	}

	return NOTIFY_OK;
}

static struct notifier_block tf_psy_nb = {
	.notifier_call = tf_psy_notifier_cb,
};
static bool tf_nb_registered;

static inline unsigned int tf_linear_headroom(int temp_mc, int start_mc,
					      int throttle_mc, int cutoff_mc)
{
	if (temp_mc <= start_mc)
		return PC_FP_ONE;
	if (temp_mc >= cutoff_mc)
		return 0;

	if (temp_mc < throttle_mc && throttle_mc > start_mc) {
		/* Ramp 1024 -> 256 across [start_mc, throttle_mc]. */
		u64 into = (u64)(temp_mc - start_mc);
		u64 span = (u64)(throttle_mc - start_mc);
		unsigned int drop = (unsigned int)div64_u64(768ULL * into, span);

		return (drop < 768U) ? (PC_FP_ONE - drop) : 256U;
	}

	if (cutoff_mc > throttle_mc) {
		/* Ramp 256 -> 0 across [throttle_mc, cutoff_mc]. */
		u64 into = (u64)(temp_mc - throttle_mc);
		u64 span = (u64)(cutoff_mc - throttle_mc);
		unsigned int drop = (unsigned int)div64_u64(256ULL * into, span);

		return (drop < 256U) ? (256U - drop) : 0U;
	}

	return 256U;
}

/*
 * PulseLink DualTherm headroom (0..1024): takes the tighter of Li-ion battery
 * thermal headroom and SoC die thermal headroom (with predictive heating-rate
 * lead on both). Lock-free, safe from any context (schedutil/PulseGov/devfreq).
 */
unsigned int pulsecore_thermflow_headroom(void)
{
	unsigned int batt_hr = PC_FP_ONE, soc_hr = PC_FP_ONE;
	bool gaming_prof;

	if (!pc_running() || !atomic_read(&tf_enabled))
		return PC_FP_ONE;

	gaming_prof = (pulsecore_profile() == PC_PROFILE_GAMING ||
		       pulsecore_profile() == PC_PROFILE_PERFORMANCE ||
		       pulsecore_game_is_active());

	if (atomic_read(&tf_metrics_valid)) {
		int temp_mc = atomic_read(&tf_state_temp_mc);
		int start_mc = READ_ONCE(temp_ramp_start_mc);
		int throttle_mc = READ_ONCE(temp_throttle_mc);
		int cutoff_mc = READ_ONCE(temp_cutoff_mc);

		if (gaming_prof) {
			start_mc += 4000;
			throttle_mc += 4000;
			cutoff_mc += 4000;
		}
		if (temp_mc >= start_mc + 1000 &&
		    atomic_read(&tf_temp_rate_mc) >= 1500)
			temp_mc += 1500;

		batt_hr = tf_linear_headroom(temp_mc, start_mc,
					     throttle_mc, cutoff_mc);
	}

	if (atomic_read(&tf_soc_valid)) {
		int smc = atomic_read(&tf_soc_temp_mc);
		int s_start = READ_ONCE(soc_ramp_start_mc);
		int s_throt = READ_ONCE(soc_throttle_mc);
		int s_cut = READ_ONCE(soc_cutoff_mc);

		if (gaming_prof) {
			s_start += 6000;
			s_throt += 6000;
			s_cut += 6000;
		}
		if (smc >= s_start + 2000 &&
		    atomic_read(&tf_soc_rate_mc) >= 2500)
			smc += 2000;

		soc_hr = tf_linear_headroom(smc, s_start, s_throt, s_cut);
	}

	return min(batt_hr, soc_hr);
}
EXPORT_SYMBOL_GPL(pulsecore_thermflow_headroom);

/*
 * Compute ThermFlow state and target charge-current limit (uA) from cached
 * battery metrics. Implements both thermal hysteresis and SOC cap hysteresis.
 */
static int tf_evaluate(int temp_mc, unsigned int battery_soc_pct,
		       enum tf_state *out_state)
{
	int start_mc = READ_ONCE(temp_ramp_start_mc);
	int throttle_mc = READ_ONCE(temp_throttle_mc);
	int cutoff_mc = READ_ONCE(temp_cutoff_mc);
	int hyst_mc = (int)READ_ONCE(hysteresis_mc);
	unsigned int max_ua = READ_ONCE(max_current_ua);
	unsigned int floor_ua = READ_ONCE(throttle_current_ua);
	unsigned int cap_pct = READ_ONCE(charge_cap_pct);
	unsigned int resume_pct = READ_ONCE(charge_resume_pct);
	bool cap_enabled = atomic_read(&tf_charge_cap_en) && cap_pct < 100;
	bool manual_bypass = atomic_read(&tf_bypass_req) != 0;
	bool profile_bypass = atomic_read(&tf_hw_bypass_en) != 0;
	int prev_state = atomic_read(&tf_state_active);
	enum tf_state state;
	unsigned int limit_ua;

	if (resume_pct >= cap_pct && cap_pct > 0)
		resume_pct = cap_pct - 1;
	if (floor_ua > max_ua)
		floor_ua = max_ua;

	/* 1. Overtemp cutoff with thermal hysteresis (highest safety priority). */
	if (temp_mc >= cutoff_mc ||
	    (prev_state == TF_STATE_CUTOFF && temp_mc > cutoff_mc - hyst_mc)) {
		state = TF_STATE_CUTOFF;
		limit_ua = 0;
		goto out;
	}

	/*
	 * 2. Hardware charge bypass:
	 *    - Immediate on standalone manual bypass_charging (any SoC).
	 *    - At/above charge_cap_pct on gaming/performance (profile_bypass).
	 *    - Auto-GamePulse leaves pc_state_profile unchanged, so it never
	 *      triggers HW bypass on balanced profile.
	 */
	if (manual_bypass ||
	    (profile_bypass &&
	     (battery_soc_pct >= cap_pct ||
	      (prev_state == TF_STATE_BYPASS && battery_soc_pct > resume_pct)))) {
		state = TF_STATE_BYPASS;
		limit_ua = 0;
		goto out;
	}

	/* 3. SOC cap with true hysteresis band [resume_pct, cap_pct]. */
	if (cap_enabled &&
	    (battery_soc_pct >= cap_pct ||
	     (prev_state == TF_STATE_CAP_HOLD && battery_soc_pct > resume_pct))) {
		state = TF_STATE_CAP_HOLD;
		limit_ua = 0;
		goto out;
	}

	/* 4. Continuous linear thermal ramp -> throttle floor (with hysteresis). */
	if (temp_mc >= throttle_mc ||
	    (prev_state == TF_STATE_THROTTLE &&
	     temp_mc > throttle_mc - (hyst_mc / 2))) {
		state = TF_STATE_THROTTLE;
		limit_ua = floor_ua;
	} else if (temp_mc >= start_mc && throttle_mc > start_mc) {
		u64 span = (u64)(throttle_mc - start_mc);
		u64 into = (u64)(temp_mc - start_mc);
		u64 range = (u64)(max_ua - floor_ua);
		u64 drop = div64_u64(range * into, span);

		state = TF_STATE_RAMP;
		limit_ua = (drop < max_ua - floor_ua) ?
			   (max_ua - (unsigned int)drop) : floor_ua;
	} else {
		state = TF_STATE_CHARGE;
		limit_ua = max_ua;
	}

out:
	atomic_set(&tf_state_active, state);
	atomic_set(&tf_state_current, (int)limit_ua);
	pulsecore_hw_bypass_sync(state == TF_STATE_BYPASS ||
				 state == TF_STATE_CAP_HOLD ||
				 state == TF_STATE_CUTOFF);
	*out_state = state;
	return (int)limit_ua;
}

int pulsecore_thermflow_filter_prop(struct power_supply *psy,
				    int psp,
				    const union power_supply_propval *val,
				    union power_supply_propval *out_val)
{
	int temp_mc;
	unsigned int soc_pct;
	enum tf_state state;
	int limit_ua;
	int target_ua;

	if (!pc_running() || !atomic_read(&tf_enabled) || !psy || !psy->desc ||
	    !val || !out_val)
		return 0;

	if (psp != POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT &&
	    psp != POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT)
		return 0;

	/* Never interfere with fuel-gauge psys or zero/negative disable writes. */
	if (val->intval <= 0)
		return 0;
	if (psy->desc->name &&
	    (!strcmp(psy->desc->name, "sc27xx-fgu") ||
	     !strcmp(psy->desc->name, "bms")))
		return 0;

	/* Queue an async refresh (never blocks or acquires psy locks here). */
	tf_schedule_refresh(pulsecore_screen_is_on() ? HZ : (5 * HZ));

	/* Do not interfere until a real battery reading has been cached. */
	if (!atomic_read(&tf_metrics_valid))
		return 0;

	temp_mc = atomic_read(&tf_state_temp_mc);
	soc_pct = (unsigned int)clamp(atomic_read(&tf_state_soc), 0, 100);
	limit_ua = tf_evaluate(temp_mc, soc_pct, &state);

	if (psp == POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT) {
		target_ua = limit_ua;
		if (val->intval > target_ua) {
			*out_val = *val;
			out_val->intval = target_ua;
			atomic64_inc(&tf_clamped_writes);
			return 1;
		}
		return 0;
	}

	/* POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT */
	if (state == TF_STATE_BYPASS) {
		target_ua = (int)READ_ONCE(bypass_current_ua);
	} else if (state == TF_STATE_CUTOFF) {
		target_ua = (int)READ_ONCE(cutoff_input_ua);
	} else if (state == TF_STATE_CAP_HOLD) {
		target_ua = (int)READ_ONCE(bypass_current_ua);
	} else if (atomic_read(&tf_gsi_resilient)) {
		target_ua = limit_ua;
	} else {
		return 0;
	}

	if (val->intval > target_ua) {
		*out_val = *val;
		out_val->intval = target_ua;
		atomic64_inc(&tf_clamped_writes);
		return 1;
	}
	return 0;
}
EXPORT_SYMBOL_GPL(pulsecore_thermflow_filter_prop);

int tf_telemetry_snprint(char *buf, size_t size)
{
	int st;

	tf_schedule_refresh(3 * HZ);
	st = atomic_read(&tf_state_active);
	if (st < 0 || st >= TF_STATE_MAX)
		st = TF_STATE_CHARGE;

	return scnprintf(buf, size,
			 "tf_enabled=%d\ntf_state=%s\ntf_temp_mc=%d\ntf_peak_temp_mc=%d\ntf_temp_rate_mc=%d\ntf_soc_temp_mc=%d\ntf_gpu_temp_mc=%d\ntf_soc_peak_mc=%d\ntf_soc=%d\ntf_current_ua=%d\ntf_headroom=%u\ntf_bypass=%d\ntf_cap=%d\ntf_clamped=%lld\n",
			 atomic_read(&tf_enabled),
			 tf_state_names[st],
			 atomic_read(&tf_state_temp_mc),
			 atomic_read(&tf_peak_temp_mc),
			 atomic_read(&tf_temp_rate_mc),
			 atomic_read(&tf_soc_valid) ? atomic_read(&tf_soc_temp_mc) : 0,
			 pulsecore_thermflow_gpu_temp_mc(),
			 atomic_read(&tf_soc_peak_mc),
			 atomic_read(&tf_state_soc),
			 atomic_read(&tf_state_current),
			 pulsecore_thermflow_headroom(),
			 atomic_read(&tf_bypass_req) || atomic_read(&tf_hw_bypass_en),
			 atomic_read(&tf_charge_cap_en),
			 (long long)atomic64_read(&tf_clamped_writes));
}

#define TF_UINT_RW(_name, _var, _max)					\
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
static struct kobj_attribute tf_attr_##_name = __ATTR(_name, 0644,	\
		_name##_show, _name##_store);

#define TF_TEMP_TRIP_RW(_name, _var, _min, _max, _lt_expr, _gt_expr, _refresh) \
static ssize_t _name##_show(struct kobject *k, struct kobj_attribute *a, \
			    char *buf)					\
{									\
	return scnprintf(buf, PAGE_SIZE, "%d\n", READ_ONCE(_var));	\
}									\
static ssize_t _name##_store(struct kobject *k, struct kobj_attribute *a, \
			     const char *buf, size_t count)		\
{									\
	int v;								\
	if (kstrtoint(buf, 0, &v) || v < (_min) || v > (_max))		\
		return -EINVAL;						\
	if (!(_lt_expr) || !(_gt_expr))					\
		return -EINVAL;						\
	WRITE_ONCE(_var, v);						\
	if (_refresh)							\
		tf_refresh_state_now();					\
	return count;							\
}									\
static struct kobj_attribute tf_attr_##_name = __ATTR(_name, 0644,	\
		_name##_show, _name##_store);

#define TF_BOOL_RW(_name, _atomic)					\
static ssize_t _name##_show(struct kobject *k, struct kobj_attribute *a, \
			    char *buf)					\
{									\
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&_atomic)); \
}									\
static ssize_t _name##_store(struct kobject *k, struct kobj_attribute *a, \
			     const char *buf, size_t count)		\
{									\
	bool v;								\
	if (kstrtobool(buf, &v))					\
		return -EINVAL;						\
	atomic_set(&_atomic, v ? 1 : 0);				\
	tf_refresh_state_now();						\
	return count;							\
}									\
static struct kobj_attribute tf_attr_##_name = __ATTR(_name, 0644,	\
		_name##_show, _name##_store);

TF_BOOL_RW(enabled, tf_enabled)
TF_BOOL_RW(bypass, tf_bypass_req)
TF_BOOL_RW(charge_cap_enabled, tf_charge_cap_en)
TF_BOOL_RW(gsi_resilient_mode, tf_gsi_resilient)

TF_TEMP_TRIP_RW(temp_ramp_start_mc, temp_ramp_start_mc, 0, 43000,
		v < READ_ONCE(temp_throttle_mc), true, true)
TF_TEMP_TRIP_RW(temp_throttle_mc, temp_throttle_mc, 0, 44000,
		v < READ_ONCE(temp_cutoff_mc),
		v > READ_ONCE(temp_ramp_start_mc), true)
TF_TEMP_TRIP_RW(temp_cutoff_mc, temp_cutoff_mc, 20000, 45000,
		true, v > READ_ONCE(temp_throttle_mc), true)
TF_TEMP_TRIP_RW(soc_ramp_start_mc, soc_ramp_start_mc, 35000, 85000,
		v < READ_ONCE(soc_throttle_mc), true, false)
TF_TEMP_TRIP_RW(soc_throttle_mc, soc_throttle_mc, 45000, 95000,
		v < READ_ONCE(soc_cutoff_mc),
		v > READ_ONCE(soc_ramp_start_mc), false)
TF_TEMP_TRIP_RW(soc_cutoff_mc, soc_cutoff_mc, 55000, 100000,
		true, v > READ_ONCE(soc_throttle_mc), false)
TF_UINT_RW(hysteresis_mc, hysteresis_mc, 20000)
TF_UINT_RW(max_current_ua, max_current_ua, 10000000)
TF_UINT_RW(throttle_current_ua, throttle_current_ua, 10000000)
TF_UINT_RW(bypass_current_ua, bypass_current_ua, 10000000)
TF_UINT_RW(charge_cap_pct, charge_cap_pct, 100)
TF_UINT_RW(charge_resume_pct, charge_resume_pct, 99)

static ssize_t peak_temp_mc_show(struct kobject *k, struct kobj_attribute *a,
				 char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&tf_peak_temp_mc));
}
static ssize_t peak_temp_mc_store(struct kobject *k, struct kobj_attribute *a,
				  const char *buf, size_t count)
{
	int v;

	if (kstrtoint(buf, 0, &v) || v != 0)
		return -EINVAL;
	atomic_set(&tf_peak_temp_mc, atomic_read(&tf_state_temp_mc));
	atomic_set(&tf_soc_peak_mc, atomic_read(&tf_soc_temp_mc));
	return count;
}
static struct kobj_attribute tf_attr_peak =
	__ATTR(peak_temp_mc, 0644, peak_temp_mc_show, peak_temp_mc_store);

static ssize_t soc_temp_mc_show(struct kobject *k, struct kobj_attribute *a,
				char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n",
			 atomic_read(&tf_soc_valid) ?
			 atomic_read(&tf_soc_temp_mc) : 0);
}
static struct kobj_attribute tf_attr_soc_temp = __ATTR_RO(soc_temp_mc);

static ssize_t thermal_headroom_show(struct kobject *k, struct kobj_attribute *a,
				     char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%u\n", pulsecore_thermflow_headroom());
}
static struct kobj_attribute tf_attr_headroom = __ATTR_RO(thermal_headroom);

static ssize_t state_show(struct kobject *k, struct kobj_attribute *a,
			  char *buf)
{
	int st = atomic_read(&tf_state_active);

	if (st < 0 || st >= TF_STATE_MAX)
		st = TF_STATE_CHARGE;

	return scnprintf(buf, PAGE_SIZE,
			 "%s temp_mc=%d peak_mc=%d soc_mc=%d gpu_mc=%d soc_peak_mc=%d soc=%d current_ua=%d headroom=%u cap=%d bypass=%d valid=%d clamped=%lld\n",
			 tf_state_names[st],
			 atomic_read(&tf_state_temp_mc),
			 atomic_read(&tf_peak_temp_mc),
			 atomic_read(&tf_soc_valid) ? atomic_read(&tf_soc_temp_mc) : 0,
			 pulsecore_thermflow_gpu_temp_mc(),
			 atomic_read(&tf_soc_peak_mc),
			 atomic_read(&tf_state_soc),
			 atomic_read(&tf_state_current),
			 pulsecore_thermflow_headroom(),
			 atomic_read(&tf_charge_cap_en),
			 atomic_read(&tf_bypass_req) || atomic_read(&tf_hw_bypass_en),
			 atomic_read(&tf_metrics_valid),
			 (long long)atomic64_read(&tf_clamped_writes));
}
static struct kobj_attribute tf_attr_state = __ATTR_RO(state);

static struct attribute *tf_attrs[] = {
	&tf_attr_enabled.attr,
	&tf_attr_bypass.attr,
	&tf_attr_charge_cap_enabled.attr,
	&tf_attr_gsi_resilient_mode.attr,
	&tf_attr_temp_ramp_start_mc.attr,
	&tf_attr_temp_throttle_mc.attr,
	&tf_attr_temp_cutoff_mc.attr,
	&tf_attr_soc_ramp_start_mc.attr,
	&tf_attr_soc_throttle_mc.attr,
	&tf_attr_soc_cutoff_mc.attr,
	&tf_attr_hysteresis_mc.attr,
	&tf_attr_max_current_ua.attr,
	&tf_attr_throttle_current_ua.attr,
	&tf_attr_bypass_current_ua.attr,
	&tf_attr_charge_cap_pct.attr,
	&tf_attr_charge_resume_pct.attr,
	&tf_attr_peak.attr,
	&tf_attr_soc_temp.attr,
	&tf_attr_headroom.attr,
	&tf_attr_state.attr,
	NULL,
};
ATTRIBUTE_GROUPS(tf);

static struct kobj_type tf_ktype = {
	.sysfs_ops	= &kobj_sysfs_ops,
	.release	= pc_static_kobj_release,
	.default_groups = tf_groups,
};

int __init thermflow_init(void)
{
	int ret;

	atomic_long_set(&tf_last_poll_jiffies, (long)(jiffies - HZ));
	pc_subsystems[PC_SUBSYS_THERMFLOW].apply_profile = tf_apply_profile;
	ret = kobject_init_and_add(&pc_subsystems[PC_SUBSYS_THERMFLOW].kobj,
				   &tf_ktype, pc_root_kobj, "%s",
				   pc_subsystems[PC_SUBSYS_THERMFLOW].name);
	if (ret)
		return ret;

	pc_subsystems[PC_SUBSYS_THERMFLOW].registered = true;
	atomic_set(&tf_active_wq, 1);
	if (!power_supply_reg_notifier(&tf_psy_nb))
		tf_nb_registered = true;
	queue_delayed_work(system_power_efficient_wq, &tf_poll_dwork, 0);
	return 0;
}

void thermflow_exit(void)
{
	atomic_set(&tf_active_wq, 0);
	smp_mb();
	if (tf_nb_registered) {
		power_supply_unreg_notifier(&tf_psy_nb);
		tf_nb_registered = false;
	}
	cancel_delayed_work_sync(&tf_poll_dwork);
#ifdef CONFIG_THERMAL
	tf_soc_tz = NULL;
	tf_gpu_tz = NULL;
#endif
	pulsecore_hw_bypass_sync(false);
	if (pc_subsystems[PC_SUBSYS_THERMFLOW].registered) {
		kobject_put(&pc_subsystems[PC_SUBSYS_THERMFLOW].kobj);
		pc_subsystems[PC_SUBSYS_THERMFLOW].registered = false;
	}
}
