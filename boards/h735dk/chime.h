/* A chime: struck notes, each a sine with its octave that dies away, computed rather than recorded.
 * Plain arithmetic with no hardware in it, so tools/chime runs it on the PC. audio.h plays one. */
#ifndef BOARD_CHIME_H
#define BOARD_CHIME_H

#include <stdint.h>

#define CHIME_HZ 16000u /* samples a second */

typedef struct {
	uint16_t hz;      /* the pitch, up to 2000: its octave is then a quarter of the sample rate */
	uint16_t at_ms;   /* when it is struck, from the chime's start */
	uint16_t half_ms; /* it loses half its strength in this time; at least 1 */
	uint16_t peak;    /* its strength when struck, in samples: at most 32767 over notes that sound together */
} chime_note_t;

/* chime_render: `n` signed 16-bit mono samples of the `k` notes into `out`. It starts at 0 and ends in
 * CHIME_FADE_MS of fading and CHIME_REST_MS of silence, however long its notes would ring. */
#define CHIME_FADE_MS 20u
#define CHIME_REST_MS 5u
void chime_render(int16_t *out, uint32_t n, const chime_note_t *notes, uint32_t k);

#endif
