/* h735_node's screen ([display], boards/h735dk/display.h): the gateway's own status, read from state
 * the node already keeps, the power mode through the screen's own cell of PowerMode ([display]
 * reads), and both NM networks through cells of the screen's own ([display] nm). Four tabs:
 *   System    the power mode with Start and Stop, and per NM network its state, the nodes
 *             requesting it, or, asleep, how long it has been silent and any frame still heard on it
 *   Overview  uptime, the whole core's CPU, the display's frame rate and touch controller
 *   Threads   every ThreadX thread and the interrupts, with the last second's CPU of each
 *   Buses     can_net and canfd_net side by side, Ethernet and DoIP, and that eth_net has no NM
 * Every tab but Threads fits its 214-pixel page in any state, no label longer than two lines;
 * Threads scrolls.
 * Under every tab, an LED chaser strip: two rows of dots, a comet hopping one dot per tick at 10 Hz —
 * can_net -> canfd_net on top, canfd_net -> can_net below, like frames routed both ways. Motion meant to be
 * discrete reads well at 10 Hz where a gliding one would stutter, and each tick recolours only a
 * dozen 6-pixel dots (drifting blobs measured 51% of the core; the strip costs a few percent).
 * Over all of it, for three seconds, an announcement: "All systems ready" when the car is in
 * Ignition or above and every node it needs requests its network, "Systems offline" when, after the
 * car was in use, both networks have been asleep for two seconds and nothing was heard on either
 * since it fell asleep (docs/vehicle-power.md).
 *
 * Every read is of a single-writer word or a read-only register: the CPU figures (display.c, from
 * cpuprof.c's samples), the FB overrun count (comm_glue.c's load cells), the link and DoIP flags the
 * net threads write, the IOC cells, and the FDCANs' PSR/ECR — whose read-to-clear fields (LEC, CEL)
 * the CAN driver does not use; it reads PSR.BO alone. Its one write is PowerButton's cell, which no
 * other thread writes.
 */
#include <stm32h735xx.h>
#include <string.h>
#include "tx_api.h"
#include "board.h"
#include "display.h"
#include "display_gen.h"
#include "audio.h"
#include "greeting_pcm.h"
#include "touch.h"
#include "netx_up.h"
#include "lvgl.h"

/* no header declares these (comm_glue.c, driver/eth/doip_netx.c) */
unsigned load_sum_overruns(void);
void ioc_get(int i, unsigned *a, unsigned *b);
void ioc_pub(int i, unsigned a, unsigned b);
int doip_net_ready(void);
int doip_stream_open(void);

/* light theme, dark text: the panel's contrast and viewing angle favour it over a dark one */
#define COL_BG    0xe9edf2
#define COL_CARD  0xffffff
#define COL_TEXT  0x111418
#define COL_MUTED 0x4a5363
#define COL_TRACK 0xd3d9e2
#define COL_TAB   0xc5ccd6
#define COL_BLUE  0x1559c7
#define COL_GREEN 0x0b7a3e
#define COL_AMBER 0xa85d00
#define COL_RED   0xc01818

typedef struct {
	lv_obj_t *state, *counters;
} can_row_t;

static lv_obj_t *g_uptime, *g_cpu_bar, *g_cpu_lbl, *g_disp_lbl, *g_threads;
static can_row_t g_can[2];
static lv_obj_t *g_link, *g_doip;
static uint32_t g_last_s = 0xFFFFFFFFu, g_last_cpu = 0xFFFFFFFFu, g_last_disp = 0xFFFFFFFFu;
static uint32_t g_last_can[2] = { 0xFFFFFFFFu, 0xFFFFFFFFu }, g_last_net = 0xFFFFFFFFu;
static uint32_t g_shown_gen; /* the table is rebuilt when display.c refreshes the loads */

static lv_obj_t *card(lv_obj_t *parent, const char *title) {
	lv_obj_t *c = lv_obj_create(parent);
	lv_obj_set_size(c, LV_PCT(100), LV_SIZE_CONTENT);
	lv_obj_set_flex_flow(c, LV_FLEX_FLOW_COLUMN);
	lv_obj_set_style_pad_all(c, 8, 0);
	lv_obj_set_style_pad_row(c, 4, 0);
	lv_obj_set_style_bg_color(c, lv_color_hex(COL_CARD), 0);
	lv_obj_set_style_text_color(c, lv_color_hex(COL_TEXT), 0);
	lv_obj_set_style_border_width(c, 0, 0);
	lv_obj_set_scrollable(c, false);
	lv_obj_t *t = lv_label_create(c);
	lv_label_set_text(t, title);
	lv_obj_set_style_text_color(t, lv_color_hex(COL_MUTED), 0);
	return c;
}

/* cards side by side, each given flex grow 1, sharing the page's width */
static lv_obj_t *row(lv_obj_t *page) {
	lv_obj_t *r = lv_obj_create(page);
	lv_obj_remove_style_all(r);
	lv_obj_set_size(r, LV_PCT(100), LV_SIZE_CONTENT);
	lv_obj_set_flex_flow(r, LV_FLEX_FLOW_ROW);
	lv_obj_set_style_pad_column(r, 6, 0);
	lv_obj_set_scrollable(r, false);
	return r;
}

/* a value line: the larger font, so the numbers read at a glance */
static lv_obj_t *value(lv_obj_t *card) {
	lv_obj_t *l = lv_label_create(card);
	lv_label_set_text(l, "");
	lv_obj_set_style_text_font(l, &lv_font_montserrat_20, 0);
	return l;
}

#define STRIP_H    22
#define STRIP_DOTS 46
#define DOT        6
#define COMET      6 /* the comet's length in dots, brightest first */

static lv_obj_t *g_strip;
static uint32_t g_step;

/* comet colour at `age` dots behind the head: the hue faded toward the strip's background */
static lv_color_t comet(uint32_t hue, int age) {
	static const uint8_t mix[COMET] = { 255, 200, 150, 105, 65, 35 };
	return lv_color_mix(lv_color_hex(hue), lv_color_hex(COL_TRACK), mix[age]);
}

/* the strip draws its own dots: ONE object, so a tick is one dirty area. As 92 dot objects it
 * was 92 — past LVGL's 32 (LV_INV_BUF_SIZE), where it gives up and redraws the whole screen. */
static void strip_draw(lv_event_t *e) {
	static const uint32_t hue[2] = { COL_BLUE, COL_GREEN };
	lv_layer_t *layer = lv_event_get_layer(e);
	lv_area_t c;
	lv_obj_get_coords(g_strip, &c);
	const int32_t pitch = 480 / STRIP_DOTS, x0 = c.x1 + (480 - pitch * (STRIP_DOTS - 1) - DOT) / 2;
	lv_draw_rect_dsc_t d;
	lv_draw_rect_dsc_init(&d);
	d.radius = LV_RADIUS_CIRCLE;
	d.bg_opa = LV_OPA_COVER;
	for (int r = 0; r < 2; r++) {
		/* row 0 runs left to right, row 1 right to left; each has two comets half a strip apart */
		for (int i = 0; i < STRIP_DOTS; i++) {
			int pos = r == 0 ? i : STRIP_DOTS - 1 - i;
			int age = ((int)g_step - pos) % (STRIP_DOTS / 2);
			if (age < 0) age += STRIP_DOTS / 2;
			d.bg_color = age < COMET ? comet(hue[r], age) : lv_color_hex(COL_TRACK);
			lv_area_t dot = { x0 + i * pitch, c.y1 + 3 + r * (DOT + 4), 0, 0 };
			dot.x2 = dot.x1 + DOT - 1;
			dot.y2 = dot.y1 + DOT - 1;
			lv_draw_rect(layer, &d, &dot);
		}
	}
}

static void strip_tick(lv_timer_t *t) {
	(void)t;
	g_step++;
	lv_obj_invalidate(g_strip);
}

/* the chaser strip along the bottom of the screen, under every tab */
static void strip(lv_obj_t *scr) {
	g_strip = lv_obj_create(scr);
	lv_obj_remove_style_all(g_strip);
	lv_obj_set_size(g_strip, LV_PCT(100), STRIP_H);
	lv_obj_align(g_strip, LV_ALIGN_BOTTOM_MID, 0, 0);
	lv_obj_set_style_bg_color(g_strip, lv_color_hex(COL_CARD), 0);
	lv_obj_set_style_bg_opa(g_strip, LV_OPA_COVER, 0);
	lv_obj_add_event_cb(g_strip, strip_draw, LV_EVENT_DRAW_MAIN, 0);
	lv_timer_create(strip_tick, 100, 0); /* 10 Hz */
}

#define GREET_MS      3000u
#define AUDIO_TRIES   3u /* of the codec's power change, per change of the car's use */
#define MODE_COMFORT  2u /* power.Mode, bits 0..7 of PowerMode: the car is in use from Comfort up, parked below it */
#define MODE_IGNITION 3u
#define QUIET_MS      2000u /* both networks asleep this long: the car's use has ended */

static lv_obj_t *g_greet, *g_greet_lbl;
static uint32_t g_greet_on, g_greet_end, g_ready;
/* the car in use since its use last ended: the farewell may be owed, and the codec is kept up for it */
static uint32_t g_was_on, g_audio_want;
/* the codec possibly powered — from any bring-up, a failed one included — until a power-down took */
static uint32_t g_audio_up, g_audio_tries;
static const int16_t *g_clip;                /* the announcement's clip, until the codec can play it */
static uint32_t g_clip_n;

/* the announcement: one phrase over the whole screen, on the top layer, hidden until it is due */
static void greet(void) {
	g_greet = lv_obj_create(lv_layer_top());
	lv_obj_remove_style_all(g_greet);
	lv_obj_set_size(g_greet, LV_PCT(100), LV_PCT(100));
	lv_obj_set_style_bg_color(g_greet, lv_color_hex(COL_BLUE), 0);
	lv_obj_set_style_bg_opa(g_greet, LV_OPA_COVER, 0);
	g_greet_lbl = lv_label_create(g_greet);
	/* the 20 pt font drawn at 2x: a 40 pt font of its own is about 70 KB of flash */
	lv_obj_set_style_text_font(g_greet_lbl, &lv_font_montserrat_20, 0);
	lv_obj_set_style_transform_scale(g_greet_lbl, 512, 0);
	lv_obj_set_style_transform_pivot_x(g_greet_lbl, LV_PCT(50), 0);
	lv_obj_set_style_transform_pivot_y(g_greet_lbl, LV_PCT(50), 0);
	lv_obj_set_style_text_color(g_greet_lbl, lv_color_hex(COL_CARD), 0);
	lv_obj_center(g_greet_lbl);
	lv_obj_add_flag(g_greet, LV_OBJ_FLAG_HIDDEN);
	/* at start, whatever a reset left the codec in, so its power-down runs on a known codec. No
	 * codec: the announcement is shown and not spoken */
	g_audio_up = 1;
	(void)audio_init();
}

static void announce(const char *text, const int16_t *clip, uint32_t n, uint32_t now) {
	lv_label_set_text(g_greet_lbl, text);
	g_clip = clip;
	g_clip_n = n;
	lv_obj_remove_flag(g_greet, LV_OBJ_FLAG_HIDDEN);
	g_greet_on = 1;
	g_greet_end = now + GREET_MS;
}

/* the announcements and the codec's power. The car's use ends once both networks have been asleep
 * for QUIET_MS (`ended`): the farewell is said if nothing was heard on either since it fell asleep
 * (`offline`),
 * and the codec goes down either way, so a node still talking cannot keep it up. PowerMode until its
 * first publish reads 0, ParkedSleep: "Systems offline" is not said at power-on */
static void greet_update(uint32_t mode, uint32_t ready, uint32_t ended, uint32_t offline, uint32_t now) {
	if ((mode & 0xFFu) >= MODE_COMFORT) g_was_on = 1;
	/* the codec up as the car comes into use (0.4 s, before its announcement), down once the
	 * farewell has played; a change that fails is tried again, a few times */
	if (g_was_on != g_audio_want) {
		g_audio_want = g_was_on;
		g_audio_tries = 0;
	}
	if (g_audio_want && !audio_ready() && g_audio_tries < AUDIO_TRIES) {
		g_audio_tries++;
		g_audio_up = 1;
		(void)audio_init();
	}
	if (ready && !g_ready) announce("All systems ready", pcm_ready, sizeof pcm_ready / sizeof pcm_ready[0], now);
	g_ready = ready;
	if (ended && g_was_on && (mode & 0xFFu) < MODE_COMFORT) {
		if (offline) announce("Systems offline", pcm_offline, sizeof pcm_offline / sizeof pcm_offline[0], now);
		g_was_on = 0;
	}
	if (g_greet_on && (int32_t)(now - g_greet_end) >= 0) {
		lv_obj_add_flag(g_greet, LV_OBJ_FLAG_HIDDEN);
		g_greet_on = 0;
	}
	if (g_clip && audio_ready()) audio_play(g_clip, g_clip_n);
	if (audio_ready() || !g_was_on) g_clip = 0; /* played, or a farewell the codec cannot play */
	if (!g_was_on && g_audio_up && g_audio_tries < AUDIO_TRIES && !audio_playing()) {
		g_audio_tries++;
		g_audio_up = audio_off() ? 0u : 1u;
	}
}

/* The System tab. The NM node ids are the system's (system.toml `nm`); `need` is the nodes each
 * network needs in Ignition and above, the networks' requesters there (docs/vehicle-power.md). */
#define NODE(id) (1ull << (id))
_Static_assert(DISPLAY_NM_N == 2, "the System tab shows can_net ([nm]) and canfd_net ([[nm_bus]])");
static const char *const net_name[DISPLAY_NM_N] = { "can_net", "canfd_net" };
static const uint64_t need[DISPLAY_NM_N] = { NODE(0x11) | NODE(0x12), NODE(0x11) | NODE(0x13) };
static const struct {
	uint8_t id;
	const char *name;
} nm_nodes[] = { { 0x11, "H735" }, { 0x12, "H755" }, { 0x13, "H723" }, { 0x14, "MP257" } };
static const char *const mode_name[] = { "Parked, asleep", "Parked, awake", "Comfort", "Ignition", "Driving" };

/* what a line shows, so it is redrawn only on a change */
typedef struct {
	char t[48];
	uint32_t col;
} shown_t;

typedef struct {
	lv_obj_t *state, *detail;
	shown_t shown[2];
	uint64_t req;          /* the nodes requesting the network, a bit per NM node id */
	uint32_t st;           /* comm/nm State */
	uint32_t asleep;
	uint32_t slept;        /* ms: the screen saw the network asleep */
	uint32_t quiet_since;  /* ms: since then, or a frame was last heard on it asleep */
	uint32_t heard, heard_id; /* frames received since it fell asleep (the comm thread's count), the last one's id */
} net_t;

static net_t g_net[DISPLAY_NM_N];
static lv_obj_t *g_mode, *g_status;
static shown_t g_shown_mode, g_shown_status;

/* Start and Stop, at the right of the power card. A press is ecu/power's Press with a new count,
 * written to PowerButton through the screen's own cell ([display] writes); the PowerMaster turns it
 * into the requests that reach it, one transition a step: Start an unlock, then a start press; Stop
 * a start press, then a lock. */
#define PRESS_START 1u
#define PRESS_STOP  2u
#define BTN_W       76
#define BTN_H       60
#define CARD_TEXT_W (480 - 2 * 6 - 2 * 8 - 2 * BTN_W - 14) /* the screen less the page's and the card's padding, the buttons and their gaps */
static lv_obj_t *g_start, *g_stop;
static uint32_t g_shown_buttons = 0xFFFFFFFFu;

static void press(lv_event_t *e) {
	static uint32_t count; /* 24 bits, never 0: 0 is no press */
	count = count >= 0xFFFFFFu ? 1u : count + 1u;
	ioc_pub(DISPLAY_OUT_POWER_BUTTON, count << 8 | (uint32_t)(uintptr_t)lv_event_get_user_data(e), 0);
}

static lv_obj_t *power_button(lv_obj_t *card, const char *text, uint32_t col, uint32_t p, int32_t x) {
	lv_obj_t *b = lv_button_create(card);
	lv_obj_set_ignore_layout(b, true);
	lv_obj_set_size(b, BTN_W, BTN_H);
	lv_obj_align(b, LV_ALIGN_RIGHT_MID, x, 0);
	lv_obj_set_style_bg_color(b, lv_color_hex(col), 0);
	lv_obj_set_style_bg_color(b, lv_color_hex(COL_TRACK), LV_STATE_DISABLED);
	lv_obj_set_style_text_color(b, lv_color_hex(COL_CARD), 0);
	lv_obj_set_style_text_color(b, lv_color_hex(COL_MUTED), LV_STATE_DISABLED);
	lv_obj_set_style_shadow_width(b, 0, 0);
	lv_obj_add_event_cb(b, press, LV_EVENT_CLICKED, (void *)(uintptr_t)p);
	lv_obj_t *l = lv_label_create(b);
	lv_label_set_text(l, text);
	lv_obj_set_style_text_font(l, &lv_font_montserrat_20, 0);
	lv_obj_center(l);
	return b;
}

/* Start below Ignition; Stop in Comfort and Ignition. In Driving neither: the car stops first. */
static void buttons_show(uint32_t m) {
	uint32_t on = (m < MODE_IGNITION ? 1u : 0u) | (m == MODE_COMFORT || m == MODE_IGNITION ? 2u : 0u);
	if (on == g_shown_buttons) return;
	g_shown_buttons = on;
	lv_obj_set_state(g_start, LV_STATE_DISABLED, !(on & 1u));
	lv_obj_set_state(g_stop, LV_STATE_DISABLED, !(on & 2u));
}

static const char *node_name(uint32_t id) {
	for (uint32_t i = 0; i < sizeof nm_nodes / sizeof nm_nodes[0]; i++)
		if (nm_nodes[i].id == id) return nm_nodes[i].name;
	return 0;
}

/* label `l` shows `t` in `col`, redrawn only when either changes */
static void show(lv_obj_t *l, shown_t *s, const char *t, uint32_t col) {
	if (s->col == col && strcmp(s->t, t) == 0) return;
	lv_snprintf(s->t, sizeof s->t, "%s", t);
	s->col = col;
	lv_label_set_text(l, t);
	lv_obj_set_style_text_color(l, lv_color_hex(col), 0);
}

/* network `i`'s two cells: a frame received while it is asleep is somebody still talking on it.
 * Until the comm thread first publishes them, it reads as asleep with nothing heard. */
static void net_read(int i, uint32_t now) {
	static const int req_cell[DISPLAY_NM_N] = DISPLAY_NM_REQ_CELLS, st_cell[DISPLAY_NM_N] = DISPLAY_NM_STATE_CELLS;
	net_t *n = &g_net[i];
	unsigned ra, rb, sa, sb;
	ioc_get(req_cell[i], &ra, &rb);
	ioc_get(st_cell[i], &sa, &sb);
	uint32_t heard = sa >> 8;
	n->req = (uint64_t)rb << 32 | ra;
	n->st = sa & 0xFFu;
	if (n->st != DISPLAY_NM_BUS_SLEEP) {
		n->asleep = 0;
		heard = 0;
	} else if (!n->asleep) {
		n->asleep = 1;
		n->slept = now;
		n->quiet_since = now;
	} else if (heard != n->heard) {
		n->quiet_since = now;
	}
	if (heard) n->heard_id = sb; /* the last frame received is one since the network fell asleep */
	n->heard = heard;
}

/* "requested by H735, H755": a node the table does not name by its id */
static void requesters_text(char *b, int cap, uint64_t req) {
	int k = lv_snprintf(b, cap, req ? "requested by" : "requested by nobody");
	const char *sep = " ";
	for (uint32_t id = 0; id < 64 && k < cap; id++) {
		if (!(req >> id & 1u)) continue;
		const char *nm = node_name(id);
		k += nm ? lv_snprintf(b + k, cap - k, "%s%s", sep, nm) : lv_snprintf(b + k, cap - k, "%snode 0x%02X", sep, (unsigned)id);
		sep = ", ";
	}
}

static void net_show(int i, uint32_t now) {
	static const char *const word[] = { "asleep", "awake, announcing", "awake", "awake, released", "going to sleep" };
	net_t *n = &g_net[i];
	char d[48];
	uint32_t quiet = now - n->quiet_since, col = COL_AMBER, dcol = COL_TEXT;
	if (n->st == DISPLAY_NM_NORMAL_OPERATION || n->st == DISPLAY_NM_REPEAT_MESSAGE) col = COL_GREEN;
	if (n->asleep && n->heard) { /* red while it is heard, its record kept until the network wakes */
		lv_snprintf(d, sizeof d, "%u heard, last 0x%X %u s ago", (unsigned)n->heard,
		            (unsigned)(n->heard_id & 0x1FFFFFFFu), (unsigned)(quiet / 1000u));
		col = quiet < QUIET_MS ? COL_RED : COL_MUTED;
		dcol = COL_RED;
	} else if (n->asleep) {
		lv_snprintf(d, sizeof d, "silent for %u s", (unsigned)(quiet / 1000u));
		col = COL_MUTED;
	} else {
		requesters_text(d, sizeof d, n->req);
	}
	show(n->state, &n->shown[0], n->st < 5 ? word[n->st] : "?", col);
	show(n->detail, &n->shown[1], d, dcol);
}

/* the Power card: the mode alone on its line, beside the buttons, and below it what the system as a
 * whole is doing; in a parked mode that is the reasons that keep it awake */
static void power_show(uint32_t mode, uint32_t ready, uint32_t offline) {
	static const char *const reason[] = { "charging", "remote", "diagnostics" };
	char t[48];
	uint32_t m = mode & 0xFFu, col = COL_MUTED;
	if (m < 5) lv_snprintf(t, sizeof t, "%s", mode_name[m]);
	else lv_snprintf(t, sizeof t, "mode %u", (unsigned)m);
	show(g_mode, &g_shown_mode, t, COL_TEXT);
	if (ready) {
		lv_snprintf(t, sizeof t, "All systems ready");
		col = COL_GREEN;
	} else if (offline) {
		lv_snprintf(t, sizeof t, "Systems offline");
	} else if (m >= MODE_IGNITION) { /* the first node a network still needs */
		uint32_t found = 0;
		for (int i = 0; i < DISPLAY_NM_N && !found; i++)
			for (uint32_t id = 0; id < 64 && !found; id++)
				if ((need[i] & ~g_net[i].req) >> id & 1u) {
					lv_snprintf(t, sizeof t, "waiting for %s on %s", node_name(id), net_name[i]);
					found = 1;
				}
		col = COL_AMBER;
	} else if (m >= MODE_COMFORT) {
		lv_snprintf(t, sizeof t, "in use");
		col = COL_TEXT;
	} else {
		int k = lv_snprintf(t, sizeof t, mode >> 8 & 7u ? "kept awake" : "going offline");
		const char *sep = ": ";
		for (uint32_t r = 0; r < 3 && k < (int)sizeof t; r++) {
			if (!(mode >> (8u + r) & 1u)) continue;
			k += lv_snprintf(t + k, sizeof t - (size_t)k, "%s%s", sep, reason[r]);
			sep = ", ";
		}
		for (int i = 0; i < DISPLAY_NM_N; i++)
			if (g_net[i].asleep && g_net[i].heard) {
				lv_snprintf(t, sizeof t, "%s heard while asleep", net_name[i]);
				col = COL_RED;
			}
	}
	show(g_status, &g_shown_status, t, col);
}

static lv_obj_t *page(lv_obj_t *tab) {
	lv_obj_set_style_bg_opa(tab, LV_OPA_TRANSP, 0);
	lv_obj_set_flex_flow(tab, LV_FLEX_FLOW_COLUMN);
	lv_obj_set_style_pad_all(tab, 6, 0);
	lv_obj_set_style_pad_row(tab, 6, 0);
	return tab;
}

/* the selected tab is the bright one: white with blue text over a darker bar */
static void style_tabs(lv_obj_t *tv) {
	lv_obj_t *bar = lv_tabview_get_tab_bar(tv);
	lv_obj_set_style_bg_color(bar, lv_color_hex(COL_TAB), 0);
	lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, 0);
	for (uint32_t i = 0; i < lv_obj_get_child_count(bar); i++) {
		lv_obj_t *b = lv_obj_get_child(bar, (int32_t)i);
		lv_obj_set_style_bg_opa(b, LV_OPA_TRANSP, 0);
		lv_obj_set_style_text_color(b, lv_color_hex(COL_MUTED), 0);
		lv_obj_set_style_bg_opa(b, LV_OPA_COVER, LV_STATE_CHECKED);
		lv_obj_set_style_bg_color(b, lv_color_hex(COL_CARD), LV_STATE_CHECKED);
		lv_obj_set_style_text_color(b, lv_color_hex(COL_BLUE), LV_STATE_CHECKED);
		lv_obj_set_style_border_color(b, lv_color_hex(COL_BLUE), LV_STATE_CHECKED);
	}
}

void ui_create(void) {
	lv_display_t *disp = lv_display_get_default();
	lv_display_set_theme(disp, lv_theme_default_init(disp, lv_color_hex(COL_BLUE), lv_color_hex(COL_GREEN), false,
	                                                 &lv_font_montserrat_14));
	lv_obj_t *scr = lv_screen_active();
	lv_obj_set_style_bg_color(scr, lv_color_hex(COL_BG), 0);
	lv_obj_set_style_text_color(scr, lv_color_hex(COL_TEXT), 0);
	lv_obj_set_scrollable(scr, false);

	lv_obj_t *tv = lv_tabview_create(scr);
	lv_obj_set_size(tv, LV_PCT(100), 272 - STRIP_H);
	lv_obj_align(tv, LV_ALIGN_TOP_MID, 0, 0);
	lv_tabview_set_tab_bar_size(tv, 36);
	lv_obj_set_style_bg_color(tv, lv_color_hex(COL_BG), 0);
	lv_obj_t *sys = page(lv_tabview_add_tab(tv, "System"));
	lv_obj_t *ov = page(lv_tabview_add_tab(tv, "Overview"));
	lv_obj_t *thr = page(lv_tabview_add_tab(tv, "Threads"));
	lv_obj_t *bus = page(lv_tabview_add_tab(tv, "Buses"));
	style_tabs(tv);

	lv_obj_t *c = card(sys, "Power mode");
	g_mode = value(c);
	g_status = lv_label_create(c);
	lv_label_set_text(g_status, "");
	lv_obj_set_width(g_mode, CARD_TEXT_W);
	lv_obj_set_width(g_status, CARD_TEXT_W);
	g_start = power_button(c, "Start", COL_GREEN, PRESS_START, -(BTN_W + 6));
	g_stop = power_button(c, "Stop", COL_RED, PRESS_STOP, 0);
	lv_obj_t *r = row(sys);
	static const char *const buses[DISPLAY_NM_N] = DISPLAY_NM_BUSES;
	for (int i = 0; i < DISPLAY_NM_N; i++) {
		char title[32];
		lv_snprintf(title, sizeof title, "%s  |  %s", net_name[i], buses[i]);
		c = card(r, title);
		lv_obj_set_flex_grow(c, 1);
		lv_obj_set_style_pad_hor(c, 6, 0); /* "requested by H735, H755" on one line */
		g_net[i].state = value(c);
		g_net[i].detail = lv_label_create(c);
		lv_obj_set_width(g_net[i].detail, LV_PCT(100));
		lv_label_set_text(g_net[i].detail, "");
	}

	c = card(ov, "h735_node  |  Central Gateway");
	g_uptime = value(c);
	c = card(ov, "CPU (every thread and interrupt, last second)");
	g_cpu_lbl = value(c);
	g_cpu_bar = lv_bar_create(c);
	lv_obj_set_size(g_cpu_bar, LV_PCT(100), 6);
	lv_bar_set_range(g_cpu_bar, 0, 1000);
	lv_obj_set_style_bg_color(g_cpu_bar, lv_color_hex(COL_TRACK), LV_PART_MAIN);
	lv_obj_set_style_bg_color(g_cpu_bar, lv_color_hex(COL_BLUE), LV_PART_INDICATOR);
	c = card(ov, "Display");
	g_disp_lbl = value(c);

	g_threads = lv_table_create(thr);
	lv_obj_set_width(g_threads, LV_PCT(100));
	lv_table_set_column_count(g_threads, 3);
	lv_table_set_column_width(g_threads, 0, 250);
	lv_table_set_column_width(g_threads, 1, 70);
	lv_table_set_column_width(g_threads, 2, 120);
	lv_obj_set_style_pad_ver(g_threads, 4, LV_PART_ITEMS);
	lv_table_set_cell_value(g_threads, 0, 0, "thread");
	lv_table_set_cell_value(g_threads, 0, 1, "prio");
	lv_table_set_cell_value(g_threads, 0, 2, "CPU");

	static const char *const names[2] = { "can_net (FDCAN1)", "canfd_net (FDCAN2)" };
	r = row(bus);
	for (int i = 0; i < 2; i++) {
		c = card(r, names[i]);
		lv_obj_set_flex_grow(c, 1);
		g_can[i].state = value(c);
		g_can[i].counters = lv_label_create(c);
		lv_label_set_text(g_can[i].counters, "");
	}
	c = card(bus, "Ethernet / DoIP");
	g_link = lv_label_create(c);
	g_doip = lv_label_create(c);
	lv_obj_t *eth_net = lv_label_create(c);
	lv_label_set_text(eth_net, "eth_net (Ethernet) is not managed by NM");
	lv_obj_set_style_text_color(eth_net, lv_color_hex(COL_MUTED), 0);

	strip(scr);
	greet();
}

static void can_update(int i, FDCAN_GlobalTypeDef *f) {
	uint32_t psr = f->PSR, ecr = f->ECR;
	uint32_t tec = ecr & FDCAN_ECR_TEC_Msk, rec = (ecr & FDCAN_ECR_REC_Msk) >> FDCAN_ECR_REC_Pos;
	uint32_t init = f->CCCR & FDCAN_CCCR_INIT;
	uint32_t key = (psr & (FDCAN_PSR_BO | FDCAN_PSR_EP | FDCAN_PSR_EW)) | (tec << 8) | (rec << 16) | (init << 31);
	if (key == g_last_can[i]) return;
	g_last_can[i] = key;
	const char *st = (psr & FDCAN_PSR_BO) ? "BUS-OFF" : (psr & FDCAN_PSR_EP) ? "error passive"
	               : (psr & FDCAN_PSR_EW) ? "warning" : init ? "stopped" : "active";
	lv_color_t col = (psr & FDCAN_PSR_BO) ? lv_color_hex(COL_RED) : (psr & (FDCAN_PSR_EP | FDCAN_PSR_EW))
	               ? lv_color_hex(COL_AMBER) : lv_color_hex(COL_GREEN);
	lv_label_set_text(g_can[i].state, st);
	lv_obj_set_style_text_color(g_can[i].state, col, 0);
	lv_label_set_text_fmt(g_can[i].counters, "TX errors %u   RX errors %u", (unsigned)tec, (unsigned)rec);
}

/* the Threads table, rebuilt once a second (when display.c refreshes the loads), busiest first */
static void threads_update(void) {
	const display_load_t *l;
	uint32_t gen;
	int n = display_loads(&l, &gen);
	if (n == 0 || gen == g_shown_gen) return;
	g_shown_gen = gen;
	int order[24];
	int k = n < 24 ? n : 24;
	for (int i = 0; i < k; i++) order[i] = i;
	for (int i = 1; i < k; i++) { /* insertion sort by CPU, descending */
		int v = order[i], j = i - 1;
		while (j >= 0 && l[order[j]].pm < l[v].pm) {
			order[j + 1] = order[j];
			j--;
		}
		order[j + 1] = v;
	}
	lv_table_set_row_count(g_threads, (uint32_t)k + 1u);
	for (int r = 0; r < k; r++) {
		const display_load_t *e = &l[order[r]];
		lv_table_set_cell_value(g_threads, (uint32_t)r + 1u, 0, e->name);
		if (e->prio == DISPLAY_NO_PRIO) lv_table_set_cell_value(g_threads, (uint32_t)r + 1u, 1, "-");
		else lv_table_set_cell_value_fmt(g_threads, (uint32_t)r + 1u, 1, "%u", e->prio);
		lv_table_set_cell_value_fmt(g_threads, (uint32_t)r + 1u, 2, "%u.%u%%", (unsigned)(e->pm / 10u),
		                            (unsigned)(e->pm % 10u));
	}
}

void ui_update(void) {
	uint32_t now = (uint32_t)(board_now_us() / 1000u);
	unsigned mode, unused;
	ioc_get(DISPLAY_SIG_POWER_MODE, &mode, &unused);
	uint32_t ready = (mode & 0xFFu) >= MODE_IGNITION, ended = 1, offline = 1;
	for (int i = 0; i < DISPLAY_NM_N; i++) {
		net_read(i, now);
		ready &= (g_net[i].req & need[i]) == need[i];
		ended &= g_net[i].asleep && now - g_net[i].slept >= QUIET_MS;
		offline &= g_net[i].asleep && now - g_net[i].slept >= QUIET_MS && !g_net[i].heard;
	}
	greet_update(mode, ready, ended, offline, now);
	power_show(mode, ready, offline);
	buttons_show(mode & 0xFFu);
	for (int i = 0; i < DISPLAY_NM_N; i++) net_show(i, now);
	uint32_t s = (uint32_t)(board_now_us() / 1000000u);
	if (s != g_last_s) {
		g_last_s = s;
		lv_label_set_text_fmt(g_uptime, "up %u d %02u:%02u:%02u", (unsigned)(s / 86400u), (unsigned)(s / 3600u % 24u),
		                      (unsigned)(s / 60u % 60u), (unsigned)(s % 60u));
	}
	uint32_t cpu = display_cpu_pm, ovr = load_sum_overruns();
	if ((cpu | (ovr << 16)) != g_last_cpu) {
		g_last_cpu = cpu | (ovr << 16);
		lv_bar_set_value(g_cpu_bar, (int32_t)cpu, LV_ANIM_OFF);
		lv_label_set_text_fmt(g_cpu_lbl, "%u.%u%%   FB overruns %u", (unsigned)(cpu / 10u), (unsigned)(cpu % 10u),
		                      (unsigned)ovr);
	}
	uint32_t disp = display_fps | ((uint32_t)display_touch_chip << 16);
	if (disp != g_last_disp) {
		g_last_disp = disp;
		const char *chip = display_touch_chip == TOUCH_GT911 ? "GT911" : display_touch_chip == TOUCH_FT5336 ? "FT5336" : "none";
		lv_label_set_text_fmt(g_disp_lbl, "%u fps   touch %s", (unsigned)display_fps, chip);
	}
	threads_update();
	can_update(0, FDCAN1);
	can_update(1, FDCAN2);
	uint32_t net = (uint32_t)net_link_up | ((uint32_t)doip_net_ready() << 1) | ((uint32_t)doip_stream_open() << 2);
	if (net != g_last_net) {
		g_last_net = net;
		ULONG ip = blob_net_addr();
		lv_label_set_text_fmt(g_link, "link %s   %u.%u.%u.%u", net_link_up ? "up" : "down", (unsigned)(ip >> 24),
		                      (unsigned)(ip >> 16 & 0xFFu), (unsigned)(ip >> 8 & 0xFFu), (unsigned)(ip & 0xFFu));
		lv_label_set_text_fmt(g_doip, "DoIP %s   tester %s", doip_net_ready() ? "listening" : "down",
		                      doip_stream_open() ? "connected" : "none");
	}
}
