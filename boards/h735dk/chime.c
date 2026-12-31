/* Chimes (chime.h). */
#include "chime.h"

#define ATTACK 64u /* samples from silence to a note's full strength: 4 ms, so its start does not click */
#define MS(ms) ((ms) * CHIME_HZ / 1000u)

/* A sine without a sine function: (s, c) is turned by w a sample, through e = 2 sin(w/2), which neither
 * grows nor dies. It starts at (0, cos(w/2)), which makes s a sine of strength 1. Both are their series,
 * right to 0.1 % up to a quarter of the sample rate. */
typedef struct { float s, c, e; } osc_t;

static osc_t osc(uint32_t hz) {
	float w = 6.2831853f * (float)hz / (float)CHIME_HZ, w2 = w * w;
	return (osc_t){ 0.0f, 1.0f - w2 / 8.0f * (1.0f - w2 / 48.0f), w * (1.0f - w2 / 24.0f * (1.0f - w2 / 80.0f)) };
}

static float osc_next(osc_t *o) {
	o->s += o->e * o->c;
	o->c -= o->e * o->s;
	return o->s;
}

static int16_t clip(float v) {
	return (int16_t)(v > 32767.0f ? 32767.0f : v < -32767.0f ? -32767.0f : v);
}

static void strike(int16_t *out, uint32_t n, const chime_note_t *t) {
	osc_t base = osc(t->hz), octave = osc(2u * t->hz);
	/* what a sample keeps of the one before: 2^(-1/half) by its series, half in samples and at least 16 */
	float x = 0.69314718f / (float)MS(t->half_ms), keep = 1.0f - x * (1.0f - x / 2.0f);
	float v = (float)t->peak;
	for (uint32_t i = MS(t->at_ms), a = 0; i < n; i++, a++) {
		float up = a < ATTACK ? (float)a / (float)ATTACK : 1.0f;
		/* the octave a quarter of it: a bell's edge, where a sine alone is a test tone */
		out[i] = clip((float)out[i] + up * v * (0.75f * osc_next(&base) + 0.25f * osc_next(&octave)));
		v *= keep;
	}
}

void chime_render(int16_t *out, uint32_t n, const chime_note_t *notes, uint32_t k) {
	for (uint32_t i = 0; i < n; i++) out[i] = 0;
	for (uint32_t i = 0; i < k; i++) strike(out, n, &notes[i]);
	for (uint32_t left = 0; left < n; left++) { /* from the end: the rest, then the fade before it */
		if (left >= MS(CHIME_REST_MS + CHIME_FADE_MS)) break;
		int32_t f = left < MS(CHIME_REST_MS) ? 0 : (int32_t)(left - MS(CHIME_REST_MS));
		out[n - 1u - left] = (int16_t)(out[n - 1u - left] * f / (int32_t)MS(CHIME_FADE_MS));
	}
}
