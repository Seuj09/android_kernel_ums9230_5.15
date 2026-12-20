/* SPDX-License-Identifier: GPL-2.0 */
/*
 * FramePulse + USAP LaunchPulse + RenderSprint + FrameIdle (v2.0.0):
 * - VBlank / panel_hz-scaled touch/scroll micro-boosts for PulseGov, devfreq, cpuidle.
 * - Zero-overhead screen-off fast paths across all interactive hooks.
 * - USAP LaunchPulse: detects BOTH Zygote/USAP forks (wake_up_new_task) AND
 *   Android 10-16 USAP pool specializations / warm app launches via
 *   __set_oom_adj() promotions to TOP_APP (oom_score_adj == 0) within 600 ms
 *   of a touch event.
 * - RenderSprint VIP + AudioShield: fast-path RT/uclamp gate + O(1) first-byte
 *   classifier steering true frame-critical threads onto Cortex-A75 (>= 576)
 *   while keeping generic helpers below A55 capacity (<= 420).
 * - FrameIdle: per-CPU VSync-aware deep-idle guard preventing 8 ms big_core-pd
 *   power-down stalls between 30/60/90 FPS frames on active VIP cores while
 *   letting all other CPUs deep-sleep normally.
 */
#define pr_fmt(fmt) "framepulse: " fmt

#include <linux/module.h>
#include <linux/sched.h>
#include <linux/sched/rt.h>
#include <linux/sched/signal.h>
#include <linux/cred.h>
#include <linux/jiffies.h>
#include <linux/math64.h>
#include <linux/atomic.h>
#include <linux/sysfs.h>
#include <linux/string.h>
#include <linux/percpu.h>
#include <linux/topology.h>
#include <uapi/linux/input-event-codes.h>
#include "pulsecore_internal.h"

#define FP_LAUNCH_TOUCH_CORR_MS		600U	/* max touch -> launch correlation */
#define FP_LAUNCH_TOUCH_CORR_LOW_RAM_MS	900U	/* 3 GB eMMC cold-launch resilience */
#define FP_THUMB_HOLD_MS		2000U	/* sustained drag threshold */
#define FP_3D_RECENT_JIFFIES		(2UL * HZ)
#define FP_FRAMEIDLE_WINDOW_MS		35U	/* covers 30/60/90 FPS VSync gaps */
#define FP_VBLANK_MIN_NS	5000000ULL	/* 200 Hz ceiling */
#define FP_VBLANK_MAX_NS	25000000ULL	/* 40 Hz floor */
#define FP_VBLANK_ACTIVE_MS	100U	/* active display scanout window */
#define FP_REF_90HZ_US		11111U	/* 90 Hz baseline frame period */
#define FP_VIP_CASS_BALANCED	576U	/* cleanly > A55 cap (544) */
#define FP_VIP_CASS_GAMING	608U
#define FP_VIP_CASS_PERF	640U
#define FP_AUDIO_CASS_MIN	448U	/* sub-A55 cap (544): snappy, zero A75 dogpile */

static atomic_t fp_enabled		= ATOMIC_INIT(1);
static atomic_t fp_thermal_derate	= ATOMIC_INIT(1);
static atomic_t fp_launch_enabled	= ATOMIC_INIT(1);
static atomic_t fp_render_sprint	= ATOMIC_INIT(1);
static atomic_t fp_frame_idle		= ATOMIC_INIT(1);
static unsigned int input_boost_ms	= 85;
static unsigned int scroll_boost_ms	= 110;
static unsigned int launch_boost_ms	= 450;
static unsigned int util_clamp_min	= 256;	/* per-1024 touch util floor */
static unsigned int launch_util_min	= 460;	/* per-1024 launch util floor */
static unsigned int launch_cass_uclamp	= 580;	/* CASS virtual uclamp.min */
static unsigned int fg_cass_uclamp;		/* sub-A55 FG CASS floor */
static unsigned int devfreq_floor_pct	= 30;	/* percent of [min..max] */
static unsigned int idle_latency_cap_us	= 300;	/* max cpuidle exit latency */

/* Wrap-safe jiffies stamps (written lock-free, ordered with fp_has_touched). */
static unsigned long fp_boost_until_jiffies;
static unsigned long fp_launch_until_jiffies;
static unsigned long fp_last_touch_jiffies;
static unsigned long fp_touch_start_jiffies;
static atomic_t fp_has_touched		= ATOMIC_INIT(0);
static atomic_t fp_launch_pid		= ATOMIC_INIT(0);
static atomic_t fp_touch_down		= ATOMIC_INIT(0);
static atomic_t fp_mt_slots_down	= ATOMIC_INIT(0);
static atomic_t fp_thumb_hold_active	= ATOMIC_INIT(0);

/* Lightweight 3D game-engine thread witness for GamePulse. */
static atomic_long_t fp_3d_seen_jiffies	= ATOMIC_LONG_INIT(0);
static atomic_t fp_has_3d_seen		= ATOMIC_INIT(0);

/* FrameRateSense: lock-free hardware VBlank refresh-rate telemetry. */
static u64 fp_last_vblank_ns;
static unsigned long fp_last_vblank_jiffies;
static atomic_t fp_has_vblank		= ATOMIC_INIT(0);
static atomic_t fp_vblank_period_us	= ATOMIC_INIT(0);

static DEFINE_PER_CPU(unsigned long, fp_vip_jiffies);
static DEFINE_PER_CPU(unsigned long, fp_boost_events);
static DEFINE_PER_CPU(unsigned long, fp_launch_events);
static DEFINE_PER_CPU(unsigned long, fp_frameidle_hits);

static void fp_apply_profile(const struct pc_profile_data *cfg)
{
	WRITE_ONCE(input_boost_ms, cfg->fp_input_boost_ms);
	WRITE_ONCE(scroll_boost_ms, cfg->fp_scroll_boost_ms);
	WRITE_ONCE(launch_boost_ms, cfg->fp_launch_boost_ms);
	WRITE_ONCE(util_clamp_min, cfg->fp_util_clamp_min);
	WRITE_ONCE(launch_util_min, cfg->fp_launch_util_min);
	WRITE_ONCE(launch_cass_uclamp, cfg->fp_launch_cass_uclamp);
	WRITE_ONCE(fg_cass_uclamp, cfg->fp_fg_cass_uclamp);
	WRITE_ONCE(devfreq_floor_pct, cfg->fp_devfreq_floor_pct);
	WRITE_ONCE(idle_latency_cap_us, cfg->fp_idle_latency_cap_us);
	atomic_set(&fp_thermal_derate, cfg->fp_thermal_derate ? 1 : 0);
}

static inline bool fp_is_big_cpu(int cpu)
{
#ifdef arch_scale_cpu_capacity
	return arch_scale_cpu_capacity(cpu) >= SCHED_CAPACITY_SCALE;
#else
	return true;
#endif
}

static inline void fp_note_3d_seen(void)
{
	unsigned long now = jiffies;
	unsigned long step = max_t(unsigned long, HZ / 20UL, 1UL);

	if (!atomic_read(&fp_has_3d_seen)) {
		atomic_long_set(&fp_3d_seen_jiffies, (long)now);
		atomic_set_release(&fp_has_3d_seen, 1);
		return;
	}
	if (time_after_eq(now,
			  (unsigned long)atomic_long_read(&fp_3d_seen_jiffies) + step))
		atomic_long_set(&fp_3d_seen_jiffies, (long)now);
}

static inline void fp_note_touch_start(void)
{
	if (!atomic_read(&fp_touch_down)) {
		WRITE_ONCE(fp_touch_start_jiffies, jiffies);
		atomic_set(&fp_thumb_hold_active, 0);
		atomic_set_release(&fp_touch_down, 1);
	}
}

static inline void fp_clear_touch_hold(void)
{
	atomic_set(&fp_mt_slots_down, 0);
	atomic_set(&fp_touch_down, 0);
	atomic_set(&fp_thumb_hold_active, 0);
}

void pulsecore_framepulse_on_screen_state(bool on)
{
	unsigned long expired = jiffies - 1UL;

	if (on)
		return;

	WRITE_ONCE(fp_boost_until_jiffies, expired);
	WRITE_ONCE(fp_launch_until_jiffies, expired);
	atomic_set(&fp_launch_pid, 0);
	fp_clear_touch_hold();
	atomic_set(&fp_has_3d_seen, 0);
}

bool pulsecore_framepulse_3d_recent(void)
{
	unsigned long seen;

	if (!pc_running() || !atomic_read(&fp_enabled) || !pulsecore_screen_is_on())
		return false;
	if (!atomic_read_acquire(&fp_has_3d_seen))
		return false;
	seen = (unsigned long)atomic_long_read(&fp_3d_seen_jiffies);
	return time_before(jiffies, seen + FP_3D_RECENT_JIFFIES);
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_3d_recent);

bool pulsecore_framepulse_is_thumb_hold(void)
{
	unsigned long now;

	if (!pc_running() || !atomic_read(&fp_enabled) || !pulsecore_screen_is_on())
		return false;
	if (!atomic_read_acquire(&fp_touch_down))
		return false;
	if (!atomic_read(&fp_thumb_hold_active))
		return false;
	now = jiffies;
	if (!atomic_read_acquire(&fp_has_touched) ||
	    !time_before(now, READ_ONCE(fp_last_touch_jiffies) + 2UL * HZ))
		return false;
	return time_after(now,
			  READ_ONCE(fp_touch_start_jiffies) +
			  msecs_to_jiffies(FP_THUMB_HOLD_MS));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_is_thumb_hold);

static inline bool fp_task_is_uclamp_boosted(struct task_struct *p)
{
#ifdef CONFIG_UCLAMP_TASK
	struct uclamp_se eff = READ_ONCE(p->uclamp[UCLAMP_MIN]);
	struct uclamp_se req = READ_ONCE(p->uclamp_req[UCLAMP_MIN]);

	return eff.value > 0 || req.value > 0;
#else
	return false;
#endif
}

static inline unsigned int fp_frame_period_us(void)
{
	unsigned int us, hz;

	if (atomic_read_acquire(&fp_has_vblank)) {
		us = (unsigned int)atomic_read(&fp_vblank_period_us);
		if (us >= 4000U)
			return us;
	}
	hz = pc_panel_hz();
	if (hz < 40U || hz > 200U)
		hz = 60U;
	return 1000000U / hz;
}

/*
 * Scale profile boost windows cleanly with active VBlank / panel refresh rate
 * (90 Hz baseline = 1.0x; 60 Hz panel scales gently to cover equivalent frames).
 */
static inline unsigned int fp_scale_boost_ms(unsigned int base_ms)
{
	unsigned int period_us, scaled;

	if (!base_ms)
		return 0;
	period_us = fp_frame_period_us();
	if (period_us <= 12500U)
		return base_ms;

	scaled = (base_ms * min(period_us, 16667U)) / FP_REF_90HZ_US;
	return min_t(unsigned int, min(scaled, base_ms + 40U), 500U);
}

static inline void fp_arm_window(unsigned int ms)
{
	unsigned long now = jiffies;
	unsigned long until = now + msecs_to_jiffies(ms);
	unsigned long prev_until = READ_ONCE(fp_boost_until_jiffies);
	bool first = !atomic_read_acquire(&fp_has_touched);

	if (!ms)
		return;

	WRITE_ONCE(fp_last_touch_jiffies, now);

	if (first || !time_before(now, prev_until))
		this_cpu_inc(fp_boost_events);

	if (first || !time_before(now, prev_until) || time_after(until, prev_until))
		WRITE_ONCE(fp_boost_until_jiffies, until);

	/* Release barrier pairs with acquire readers so timestamps are visible. */
	if (first)
		atomic_set_release(&fp_has_touched, 1);
}

static void fp_arm_launch(pid_t tgid)
{
	unsigned long now = jiffies;
	unsigned long last_touch;
	unsigned int ms, corr_ms;

	if (tgid <= 0)
		return;
	if (!atomic_read_acquire(&fp_has_touched))
		return;
	if (pulsecore_guard_is_degraded())
		return;

	corr_ms = pc_is_low_ram() ?
		  FP_LAUNCH_TOUCH_CORR_LOW_RAM_MS : FP_LAUNCH_TOUCH_CORR_MS;
	last_touch = READ_ONCE(fp_last_touch_jiffies);
	if (!time_before(now, last_touch + msecs_to_jiffies(corr_ms)))
		return;

	ms = READ_ONCE(launch_boost_ms);
	if (!ms)
		return;

	/* Avoid double-counting when both Zygote fork and oom_adj promote fire. */
	if (atomic_read(&fp_launch_pid) == tgid &&
	    time_before(now, READ_ONCE(fp_launch_until_jiffies)))
		return;

	atomic_set(&fp_launch_pid, tgid);
	WRITE_ONCE(fp_launch_until_jiffies, now + msecs_to_jiffies(ms));
	this_cpu_inc(fp_launch_events);
	pulsecore_pulsegov_kick(max(READ_ONCE(util_clamp_min),
				    READ_ONCE(launch_util_min)));
}

/*
 * Called from drivers/input/input.c:input_handle_event().
 * Filters strictly to real touchscreen & interactive physical keys.
 */
void pulsecore_framepulse_input_event(unsigned int type, unsigned int code,
				      int value)
{
	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on())
		return;

	if (type == EV_ABS) {
		if (code == ABS_MT_TRACKING_ID) {
			if (value >= 0) {
				if (atomic_read(&fp_mt_slots_down) < 10)
					atomic_inc(&fp_mt_slots_down);
				fp_note_touch_start();
				fp_arm_window(fp_scale_boost_ms(READ_ONCE(input_boost_ms)));
				pulsecore_pulsegov_kick(READ_ONCE(util_clamp_min));
			} else if (atomic_dec_if_positive(&fp_mt_slots_down) <= 0) {
				fp_clear_touch_hold();
			}
		} else if (code == ABS_MT_POSITION_X ||
			   code == ABS_MT_POSITION_Y) {
			fp_note_touch_start();
			if (!atomic_read(&fp_thumb_hold_active) &&
			    time_after(jiffies,
				       READ_ONCE(fp_touch_start_jiffies) +
				       msecs_to_jiffies(FP_THUMB_HOLD_MS)))
				atomic_set(&fp_thumb_hold_active, 1);
			fp_arm_window(fp_scale_boost_ms(READ_ONCE(scroll_boost_ms)));
		}
		return;
	}

	if (type == EV_KEY) {
		if (code == BTN_TOUCH) {
			if (value > 0) {
				fp_note_touch_start();
				fp_arm_window(fp_scale_boost_ms(READ_ONCE(input_boost_ms)));
				pulsecore_pulsegov_kick(READ_ONCE(util_clamp_min));
			} else {
				fp_clear_touch_hold();
			}
			return;
		}
		/* Do not boost on KEY_POWER while screen is on (screen-off press). */
		if (value > 0) {
			switch (code) {
			case KEY_VOLUMEUP:
			case KEY_VOLUMEDOWN:
			case KEY_HOME:
			case KEY_BACK:
				fp_arm_window(fp_scale_boost_ms(READ_ONCE(input_boost_ms)));
				pulsecore_pulsegov_kick(READ_ONCE(util_clamp_min));
				break;
			default:
				break;
			}
		}
	}
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_input_event);

/*
 * LaunchPulse fork path: called from kernel/sched/core.c:wake_up_new_task().
 * Catches classic Zygote ("zygote*", "main" under root UID) and USAP forks
 * within FP_LAUNCH_TOUCH_CORR_MS of a touch event.
 */
void pulsecore_framepulse_on_fork(struct task_struct *parent,
				  struct task_struct *child)
{
	bool is_zygote = false;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !atomic_read(&fp_launch_enabled) || !pulsecore_screen_is_on() ||
	    !parent || !child)
		return;
	if (child->flags & (PF_KTHREAD | PF_EXITING))
		return;

	/* Fast first-byte filter: zygote*, usap*, or root-owned "main" (ZygoteInit). */
	if (parent->comm[0] == 'z' && !strncmp(parent->comm, "zygote", 6))
		is_zygote = true;
	else if (parent->comm[0] == 'u' && !strncmp(parent->comm, "usap", 4))
		is_zygote = true;
	else if (parent->comm[0] == 'm' && !strcmp(parent->comm, "main") &&
		 uid_eq(task_uid(parent), GLOBAL_ROOT_UID) &&
		 parent->tgid != child->tgid)
		is_zygote = true;

	if (!is_zygote)
		return;

	fp_arm_launch(child->tgid);
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_on_fork);

/*
 * USAP LaunchPulse promotion path: called from fs/proc/base.c:__set_oom_adj()
 * when ActivityManagerService promotes a USAP-specialized or cached app to
 * TOP_APP (oom_score_adj == 0). Also keeps MemPulse fg_chain cleanly synced.
 */
void pulsecore_framepulse_on_fg_promote(struct task_struct *task,
					short prev_adj)
{
	if (!pc_running() || !task)
		return;
	if (task->flags & (PF_KTHREAD | PF_EXITING))
		return;

	pulsecore_mempulse_note_fg_task(task);

	if (!atomic_read(&fp_enabled) || !atomic_read(&fp_launch_enabled) ||
	    !pulsecore_screen_is_on())
		return;
	if (prev_adj <= 0)
		return;

	fp_arm_launch(task->tgid);
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_on_fg_promote);

/*
 * FrameIdle stamp: called lock-freely when a RenderSprint or BinderPulse VIP
 * thread runs on @cpu so cpuidle skips 8 ms deep power-down between VSyncs.
 */
void pulsecore_framepulse_note_vip_cpu(int cpu)
{
	unsigned long now;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !atomic_read(&fp_frame_idle) || !pulsecore_screen_is_on())
		return;
	if ((unsigned int)cpu >= nr_cpu_ids)
		return;

	now = jiffies;
	if (unlikely(!now))
		now = 1UL;
	WRITE_ONCE(per_cpu(fp_vip_jiffies, cpu), now);
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_note_vip_cpu);

/*
 * FrameRateSense (PulseSync-X): zero-polling hardware VBlank telemetry called
 * from drm_handle_vblank() on primary CRTC (pipe 0). Tracks live display
 * refresh rate (e.g. 60 Hz vs 90 Hz) and active scanout state lock-freely.
 */
void pulsecore_framepulse_on_vblank(u64 ts_ns)
{
	u64 prev;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on() || !ts_ns)
		return;

	prev = READ_ONCE(fp_last_vblank_ns);
	WRITE_ONCE(fp_last_vblank_ns, ts_ns);
	WRITE_ONCE(fp_last_vblank_jiffies, jiffies);

	if (prev && ts_ns > prev) {
		u64 dt_ns = ts_ns - prev;

		if (dt_ns >= FP_VBLANK_MIN_NS && dt_ns <= FP_VBLANK_MAX_NS) {
			unsigned int dt_us = (unsigned int)div_u64(dt_ns, 1000U);
			unsigned int old_us =
				(unsigned int)atomic_read(&fp_vblank_period_us);
			unsigned int new_us = old_us ?
				((old_us * 3U + dt_us) >> 2) : dt_us;

			atomic_set(&fp_vblank_period_us, (int)new_us);
		}
	}

	if (!atomic_read(&fp_has_vblank))
		atomic_set_release(&fp_has_vblank, 1);
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_on_vblank);

bool pulsecore_framepulse_vblank_active(void)
{
	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on())
		return false;
	if (!atomic_read_acquire(&fp_has_vblank))
		return false;
	return time_before(jiffies,
			   READ_ONCE(fp_last_vblank_jiffies) +
			   msecs_to_jiffies(FP_VBLANK_ACTIVE_MS));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_vblank_active);

unsigned int pulsecore_framepulse_display_hz(void)
{
	unsigned int us;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on())
		return 0;
	if (atomic_read_acquire(&fp_has_vblank)) {
		us = (unsigned int)atomic_read(&fp_vblank_period_us);
		if (us >= 4000U)
			return (1000000U + (us >> 1)) / us;
	}
	return pc_panel_hz();
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_display_hz);

/*
 * RenderSprint (v2.0.0): zero-daemon, fast-path RT/uclamp/policy gate + O(1)
 * first-byte dispatch for strictly frame-critical compositor, render, input,
 * Flutter/Chromium, and game-engine main/gfx threads. Immediately returns
 * false when screen is off or for non-RT/non-uclamp background tasks before
 * touching comm string comparisons.
 */
bool pulsecore_is_render_thread(struct task_struct *p)
{
	const char *c;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !atomic_read(&fp_render_sprint) || !pulsecore_screen_is_on() || !p)
		return false;
	if (p->flags & (PF_KTHREAD | PF_EXITING))
		return false;

	/* Fast O(1) RT/uclamp/policy gate before string comparisons. */
	if (!rt_task(p)) {
		if (p->policy == SCHED_BATCH || p->policy == SCHED_IDLE ||
		    task_nice(p) >= 5)
			return false;
		if (!fp_task_is_uclamp_boosted(p) && likely(p->signal) &&
		    READ_ONCE(p->signal->oom_score_adj) > 200)
			return false;
	}

	c = p->comm;
	switch (c[0]) {
	case 'R':
		if (!strncmp(c, "RHIThread", 9) ||
		    !strncmp(c, "RenderLoop", 10)) {
			fp_note_3d_seen();
			return true;
		}
		return !strncmp(c, "RenderThread", 12) ||
		       !strncmp(c, "RenderEngine", 12);
	case 's':
		return !strncmp(c, "surfaceflinger", 14);
	case 'S':
		return !strncmp(c, "SurfaceView", 11) ||
		       !strncmp(c, "SDLThread", 9);
	case 'h':
		return !strncmp(c, "hwuiTask", 8);
	case 'U':
		if (!strncmp(c, "UnityMain", 9) ||
		    !strncmp(c, "UnityChoreograp", 15)) {
			fp_note_3d_seen();
			return true;
		}
		return !strncmp(c, "UnityGfx", 8);
	case 'G':
		if (!strncmp(c, "GameThread", 10) ||
		    !strncmp(c, "GPUThread", 9)) {
			fp_note_3d_seen();
			return true;
		}
		return !strncmp(c, "GLThread", 8);
	case 'E':
		if (!strncmp(c, "EmuThread", 9)) {
			fp_note_3d_seen();
			return true;
		}
		return false;
	case 'I':
		return !strncmp(c, "InputDispatch", 13) ||
		       !strncmp(c, "InputReader", 11);
	case 'v':
		return !strncmp(c, "vkQueue", 7);
	case 'V':
		if (!strncmp(c, "Vulkan", 6)) {
			fp_note_3d_seen();
			return true;
		}
		return false;
	case 'm':
		return !strncmp(c, "mali-cmar", 9);
	case 'C':
		return !strncmp(c, "Compositor", 10) ||
		       !strncmp(c, "CrRendererMain", 14);
	case '1':
		return !strncmp(c, "1.raster", 8) ||
		       !strncmp(c, "1.ui", 4);
	default:
		return false;
	}
}
EXPORT_SYMBOL_GPL(pulsecore_is_render_thread);

/*
 * AudioShield (v2.0.0): fast-path RT/uclamp/policy gate + O(1) first-byte
 * classifier for hard audio mixers AND CFS video/media audio feeder threads.
 * Stays active during screen-off so background audio playback never XRUNs.
 */
bool pulsecore_is_audio_thread(struct task_struct *p)
{
	const char *c;

	if (!pc_running() || !atomic_read(&fp_enabled) || !p)
		return false;
	if (p->flags & (PF_KTHREAD | PF_EXITING))
		return false;

	/* Fast O(1) RT/uclamp/policy gate before string comparisons. */
	if (!rt_task(p)) {
		if (p->policy == SCHED_BATCH || p->policy == SCHED_IDLE)
			return false;
		if (task_nice(p) >= 5 && !fp_task_is_uclamp_boosted(p))
			return false;
	}

	c = p->comm;
	switch (c[0]) {
	case 'A':
		return !strncmp(c, "AudioOut_", 9) ||
		       !strncmp(c, "AAudio", 6) ||
		       !strncmp(c, "AudioTrack", 10) ||
		       !strncmp(c, "AudioMix", 8) ||
		       !strncmp(c, "AudioDecoder", 12);
	case 'F':
		return !strncmp(c, "FastMixer", 9) ||
		       !strncmp(c, "FMOD", 4);
	case 'E':
		return !strncmp(c, "ExoPlayer:Playb", 15);
	case 'M':
		return !strncmp(c, "MediaCodec_loop", 15) ||
		       !strncmp(c, "MediaTrack", 10);
	case 'C':
		return !strncmp(c, "CodecLooper", 11);
	case 'N':
		return !strncmp(c, "NuPlayerDecoder", 15);
	case 'a':
		return !strncmp(c, "audioserver", 11);
	case 'm':
		return !strncmp(c, "media.swcodec", 13);
	default:
		return false;
	}
}
EXPORT_SYMBOL_GPL(pulsecore_is_audio_thread);

bool pulsecore_framepulse_launch_active(void)
{
	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !atomic_read(&fp_launch_enabled) || !pulsecore_screen_is_on())
		return false;
	if (!atomic_read(&fp_launch_pid))
		return false;
	return time_before(jiffies, READ_ONCE(fp_launch_until_jiffies));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_launch_active);

bool pulsecore_framepulse_boost_active(void)
{
	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on())
		return false;
	if (pulsecore_framepulse_launch_active())
		return true;
	if (!atomic_read_acquire(&fp_has_touched))
		return false;
	return time_before(jiffies, READ_ONCE(fp_boost_until_jiffies));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_boost_active);

static inline unsigned int fp_apply_derate(unsigned int val)
{
	unsigned int gscale, headroom = PC_FP_ONE, eff;

	if (!val)
		return 0;
	gscale = pulsecore_guard_boost_scale();
	if (!gscale)
		return 0;
	if (atomic_read(&fp_thermal_derate))
		headroom = pulsecore_thermflow_headroom();
	/* Use tightest constraint (avoid harsh double-squaring in guarded mode). */
	eff = min(headroom, gscale);
	return (unsigned int)(((u64)val * eff) >> 10);
}

/* Called by schedutil/PulseGov: per-1024 utilization floor; 0 = off. */
unsigned int pulsecore_framepulse_util_floor(void)
{
	if (pulsecore_framepulse_launch_active())
		return fp_apply_derate(max(READ_ONCE(util_clamp_min),
					   READ_ONCE(launch_util_min)));
	if (!pulsecore_framepulse_boost_active())
		return 0;
	return fp_apply_derate(READ_ONCE(util_clamp_min));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_util_floor);

/*
 * Called by CASS (cass_best_cpu):
 * 1. During LaunchPulse: steers the launching app (pid/tgid == fp_launch_pid)
 *    onto Cortex-A75 big cores for fast cold/warm start.
 * 2. RenderSprint VIP threads: get big-core virtual uclamp (>= 576, cleanly >
 *    A55 capacity 544) in smooth/gaming/ultra or during active touch.
 * 3. Generic top-app threads (oom_score_adj == 0, nice < 5): receive sub-A55
 *    fg_cass_uclamp (<= 420) so all 40+ helper threads spread cleanly across
 *    all 8 cores instead of dogpiling onto the 2 Cortex-A75 cores.
 */
unsigned int pulsecore_framepulse_cass_uclamp_min(struct task_struct *p)
{
	unsigned int uc = 0;
	bool is_vip;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on() || !p)
		return 0;
	if (p->flags & (PF_KTHREAD | PF_EXITING))
		return 0;

	if (pulsecore_framepulse_launch_active()) {
		pid_t lpid = (pid_t)atomic_read(&fp_launch_pid);

		if (p->pid == lpid || p->tgid == lpid)
			uc = READ_ONCE(launch_cass_uclamp);
	}

	is_vip = pulsecore_is_render_thread(p);
	if (is_vip) {
		unsigned int vip_uc = READ_ONCE(fg_cass_uclamp);
		enum pulsecore_profile prof = pulsecore_profile();

		if (prof == PC_PROFILE_PERFORMANCE && vip_uc < FP_VIP_CASS_PERF)
			vip_uc = FP_VIP_CASS_PERF;
		else if (prof == PC_PROFILE_GAMING && vip_uc < FP_VIP_CASS_GAMING)
			vip_uc = FP_VIP_CASS_GAMING;
		else if ((prof == PC_PROFILE_BALANCED ||
			  pulsecore_framepulse_boost_active()) &&
			 vip_uc < FP_VIP_CASS_BALANCED)
			vip_uc = FP_VIP_CASS_BALANCED;

		if (vip_uc > uc)
			uc = vip_uc;
	} else if (pulsecore_is_audio_thread(p) ||
		   (p->comm[0] == 'A' && !strncmp(p->comm, "ANGLE-Worker", 12))) {
		unsigned int aud_uc = max(READ_ONCE(fg_cass_uclamp),
					  FP_AUDIO_CASS_MIN);

		if (aud_uc > uc)
			uc = aud_uc;
	} else if (likely(p->signal) &&
		   READ_ONCE(p->signal->oom_score_adj) == 0 &&
		   task_nice(p) < 5 &&
		   p->policy != SCHED_BATCH && p->policy != SCHED_IDLE) {
		unsigned int fg_uc = READ_ONCE(fg_cass_uclamp);

		if (fg_uc > uc)
			uc = fg_uc;
	}

	return uc ? fp_apply_derate(uc) : 0;
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_cass_uclamp_min);

/* Called by simple_ondemand devfreq: percent of [min_freq..max_freq]; 0 = off. */
unsigned int pulsecore_framepulse_devfreq_floor_pct(void)
{
	if (!pulsecore_framepulse_boost_active())
		return 0;
	return fp_apply_derate(READ_ONCE(devfreq_floor_pct));
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_devfreq_floor_pct);

/*
 * Called by cpuidle (menu/teo) on the local CPU: max exit latency (us); 0 = off.
 * Combines touch/launch idle cap with FrameIdle per-CPU VSync guard so active
 * VIP render/game cores skip 8 ms big_core-pd stalls between frames while
 * idle non-VIP cores still deep-sleep normally.
 */
unsigned int pulsecore_framepulse_idle_latency_cap_us(void)
{
	unsigned int cap, gscale, headroom = PC_FP_ONE;
	enum pulsecore_profile prof;

	if (!pc_running() || !atomic_read(&fp_enabled) ||
	    !pulsecore_screen_is_on())
		return 0;

	cap = READ_ONCE(idle_latency_cap_us);
	if (!cap)
		return 0;

	gscale = pulsecore_guard_boost_scale();
	if (!gscale)
		return 0;
	if (atomic_read(&fp_thermal_derate)) {
		headroom = pulsecore_thermflow_headroom();
		if (headroom < 256U)
			return 0;
	}

	if (pulsecore_framepulse_boost_active()) {
		if (!pulsecore_framepulse_is_thumb_hold() ||
		    fp_is_big_cpu(raw_smp_processor_id()))
			return cap;
		/*
		 * Sustained thumb-hold (> 2s drag): let idle little cores
		 * deep-sleep unless recently VIP-stamped on this CPU.
		 */
		{
			unsigned long vip_j = raw_cpu_read(fp_vip_jiffies);

			if (vip_j && time_before(jiffies,
						 vip_j + msecs_to_jiffies(FP_FRAMEIDLE_WINDOW_MS)))
				return cap;
		}
		return 0;
	}

	if (!atomic_read(&fp_frame_idle))
		return 0;

	prof = pulsecore_profile();
	if ((prof == PC_PROFILE_BALANCED || prof == PC_PROFILE_GAMING ||
	     prof == PC_PROFILE_PERFORMANCE) && min(headroom, gscale) >= 512U) {
		unsigned long vip_j = raw_cpu_read(fp_vip_jiffies);
		unsigned int p_us = fp_frame_period_us();
		unsigned int win_ms;

		if (atomic_read_acquire(&fp_has_vblank) &&
		    !pulsecore_framepulse_vblank_active())
			return 0;

		win_ms = clamp((p_us * 2U) / 1000U + 2U,
			       20U, FP_FRAMEIDLE_WINDOW_MS);

		if (vip_j && time_before(jiffies,
					 vip_j + msecs_to_jiffies(win_ms))) {
			this_cpu_inc(fp_frameidle_hits);
			return cap;
		}
	}

	return 0;
}
EXPORT_SYMBOL_GPL(pulsecore_framepulse_idle_latency_cap_us);

int fp_telemetry_snprint(char *buf, size_t size)
{
	unsigned long boosts = 0, launches = 0, fidle = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		boosts += per_cpu(fp_boost_events, cpu);
		launches += per_cpu(fp_launch_events, cpu);
		fidle += per_cpu(fp_frameidle_hits, cpu);
	}

	return scnprintf(buf, size,
			 "fp_enabled=%d\nfp_active=%d\nfp_launch_active=%d\nfp_boosts=%lu\nfp_launches=%lu\nfp_frameidle_hits=%lu\nfp_eff_util=%u\nfp_eff_devfreq=%u\nfp_disp_hz=%u\nfp_vblank_active=%d\n",
			 atomic_read(&fp_enabled),
			 pulsecore_framepulse_boost_active() ? 1 : 0,
			 pulsecore_framepulse_launch_active() ? 1 : 0,
			 boosts, launches, fidle,
			 fp_apply_derate(READ_ONCE(util_clamp_min)),
			 fp_apply_derate(READ_ONCE(devfreq_floor_pct)),
			 pulsecore_framepulse_display_hz(),
			 pulsecore_framepulse_vblank_active() ? 1 : 0);
}

static ssize_t enabled_show(struct kobject *k, struct kobj_attribute *a, char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&fp_enabled));
}
static ssize_t enabled_store(struct kobject *k, struct kobj_attribute *a,
			     const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&fp_enabled, v ? 1 : 0);
	return count;
}
static struct kobj_attribute fp_attr_enabled =
	__ATTR(enabled, 0644, enabled_show, enabled_store);

static ssize_t thermal_derate_show(struct kobject *k, struct kobj_attribute *a,
				   char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&fp_thermal_derate));
}
static ssize_t thermal_derate_store(struct kobject *k, struct kobj_attribute *a,
				    const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&fp_thermal_derate, v ? 1 : 0);
	return count;
}
static struct kobj_attribute fp_attr_derate =
	__ATTR(thermal_derate, 0644, thermal_derate_show, thermal_derate_store);

static ssize_t launch_enabled_show(struct kobject *k, struct kobj_attribute *a,
				   char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&fp_launch_enabled));
}
static ssize_t launch_enabled_store(struct kobject *k, struct kobj_attribute *a,
				    const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&fp_launch_enabled, v ? 1 : 0);
	return count;
}
static struct kobj_attribute fp_attr_launch_en =
	__ATTR(launch_enabled, 0644, launch_enabled_show, launch_enabled_store);

static ssize_t frame_idle_show(struct kobject *k, struct kobj_attribute *a,
			       char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&fp_frame_idle));
}
static ssize_t frame_idle_store(struct kobject *k, struct kobj_attribute *a,
				const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&fp_frame_idle, v ? 1 : 0);
	return count;
}
static struct kobj_attribute fp_attr_frame_idle =
	__ATTR(frame_idle, 0644, frame_idle_show, frame_idle_store);

static ssize_t boost_active_show(struct kobject *k, struct kobj_attribute *a,
				 char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n",
			 pulsecore_framepulse_boost_active() ? 1 : 0);
}
static struct kobj_attribute fp_attr_active = __ATTR_RO(boost_active);

static ssize_t last_touch_age_ms_show(struct kobject *k,
				      struct kobj_attribute *a, char *buf)
{
	if (!atomic_read_acquire(&fp_has_touched))
		return scnprintf(buf, PAGE_SIZE, "0\n");
	return scnprintf(buf, PAGE_SIZE, "%u\n",
			 jiffies_to_msecs(jiffies -
					  READ_ONCE(fp_last_touch_jiffies)));
}
static struct kobj_attribute fp_attr_age = __ATTR_RO(last_touch_age_ms);

static ssize_t stats_show(struct kobject *k, struct kobj_attribute *a,
			  char *buf)
{
	unsigned long boosts = 0, launches = 0, fidle = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		boosts += per_cpu(fp_boost_events, cpu);
		launches += per_cpu(fp_launch_events, cpu);
		fidle += per_cpu(fp_frameidle_hits, cpu);
	}

	return scnprintf(buf, PAGE_SIZE,
			 "active=%d launch_active=%d boost_events=%lu launches=%lu frameidle=%lu util_floor=%u eff_util=%u devfreq_pct=%u eff_devfreq=%u idle_cap_us=%u headroom=%u guard=%u\n",
			 pulsecore_framepulse_boost_active() ? 1 : 0,
			 pulsecore_framepulse_launch_active() ? 1 : 0,
			 boosts, launches, fidle,
			 READ_ONCE(util_clamp_min),
			 fp_apply_derate(READ_ONCE(util_clamp_min)),
			 READ_ONCE(devfreq_floor_pct),
			 fp_apply_derate(READ_ONCE(devfreq_floor_pct)),
			 READ_ONCE(idle_latency_cap_us),
			 pulsecore_thermflow_headroom(),
			 pulsecore_guard_boost_scale());
}
static struct kobj_attribute fp_attr_stats = __ATTR_RO(stats);

#define FP_UINT_RW(_name, _var, _max)					\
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
static struct kobj_attribute fp_attr_##_name = __ATTR(_name, 0644,	\
		_name##_show, _name##_store);

FP_UINT_RW(input_boost_ms, input_boost_ms, 500)
FP_UINT_RW(scroll_boost_ms, scroll_boost_ms, 500)
FP_UINT_RW(launch_boost_ms, launch_boost_ms, 1500)
FP_UINT_RW(util_clamp_min, util_clamp_min, 1024)
FP_UINT_RW(launch_util_min, launch_util_min, 1024)
FP_UINT_RW(launch_cass_uclamp, launch_cass_uclamp, 1024)
FP_UINT_RW(fg_cass_uclamp, fg_cass_uclamp, 1024)
FP_UINT_RW(devfreq_floor_pct, devfreq_floor_pct, 100)
FP_UINT_RW(idle_latency_cap_us, idle_latency_cap_us, 10000)

static ssize_t render_sprint_show(struct kobject *k, struct kobj_attribute *a,
				  char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "%d\n", atomic_read(&fp_render_sprint));
}
static ssize_t render_sprint_store(struct kobject *k, struct kobj_attribute *a,
				   const char *buf, size_t count)
{
	bool v;

	if (kstrtobool(buf, &v))
		return -EINVAL;
	atomic_set(&fp_render_sprint, v ? 1 : 0);
	return count;
}
static struct kobj_attribute fp_attr_render_sprint =
	__ATTR(render_sprint, 0644, render_sprint_show, render_sprint_store);

static struct attribute *fp_attrs[] = {
	&fp_attr_enabled.attr,
	&fp_attr_derate.attr,
	&fp_attr_launch_en.attr,
	&fp_attr_render_sprint.attr,
	&fp_attr_frame_idle.attr,
	&fp_attr_active.attr,
	&fp_attr_age.attr,
	&fp_attr_input_boost_ms.attr,
	&fp_attr_scroll_boost_ms.attr,
	&fp_attr_launch_boost_ms.attr,
	&fp_attr_util_clamp_min.attr,
	&fp_attr_launch_util_min.attr,
	&fp_attr_launch_cass_uclamp.attr,
	&fp_attr_fg_cass_uclamp.attr,
	&fp_attr_devfreq_floor_pct.attr,
	&fp_attr_idle_latency_cap_us.attr,
	&fp_attr_stats.attr,
	NULL,
};
ATTRIBUTE_GROUPS(fp);

static struct kobj_type fp_ktype = {
	.sysfs_ops	= &kobj_sysfs_ops,
	.release	= pc_static_kobj_release,
	.default_groups = fp_groups,
};

int __init framepulse_init(void)
{
	int ret;

	WRITE_ONCE(fp_boost_until_jiffies, jiffies);
	WRITE_ONCE(fp_launch_until_jiffies, jiffies);
	WRITE_ONCE(fp_last_touch_jiffies, jiffies);
	WRITE_ONCE(fp_touch_start_jiffies, jiffies);
	pc_subsystems[PC_SUBSYS_FRAMEPULSE].apply_profile = fp_apply_profile;
	ret = kobject_init_and_add(&pc_subsystems[PC_SUBSYS_FRAMEPULSE].kobj,
				   &fp_ktype, pc_root_kobj, "%s",
				   pc_subsystems[PC_SUBSYS_FRAMEPULSE].name);
	if (!ret)
		pc_subsystems[PC_SUBSYS_FRAMEPULSE].registered = true;
	return ret;
}

void framepulse_exit(void)
{
	if (pc_subsystems[PC_SUBSYS_FRAMEPULSE].registered) {
		kobject_put(&pc_subsystems[PC_SUBSYS_FRAMEPULSE].kobj);
		pc_subsystems[PC_SUBSYS_FRAMEPULSE].registered = false;
	}
}
