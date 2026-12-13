/* STM32H735G-DK audio out: the codec's headphone output, the green jack (CN10).
 *
 * The codec is on I2C4 with the touch controller, so both calls are the display thread's: a
 * screen calls audio_init, audio_play and audio_off from ui_create and ui_update. SAI1 drives the audio
 * pins (PF6..PF9), which the board shares with STMod+ pins 1-4, Pmod pins 1-4 and Arduino
 * D10-D13: nothing may be connected there on a node that calls audio_init, and a display image
 * refuses an io point on them (display.c board_display_pin). */
#ifndef BOARD_AUDIO_H
#define BOARD_AUDIO_H

#include <stdint.h>

/* audio_init: the codec and the audio interface brought up (about 0.4 s, slept); 1 when the codec
 * answered, 0 when it did not or the audio clock is not running — the pins are then left alone
 * and audio_play does nothing. */
int audio_init(void);

/* audio_play: play `n` (at most 65535) signed 16-bit mono samples at 16 kHz, replacing a clip still
 * playing. Returns at once: `pcm` is read while it plays, so it stays valid (a const array), and
 * it ends in silence, since once it has played the interface repeats its last sample or sends 0. */
void audio_play(const int16_t *pcm, uint32_t n);

/* audio_ready: 1 from a successful audio_init until audio_off: audio_play plays. */
int audio_ready(void);

/* audio_playing: 1 while a clip is being sent to the codec. */
int audio_playing(void);

/* audio_off: the codec powered down (outputs muted, then its software reset, which leaves every
 * block off), the audio interface's clock stopped and its pins analog, until the next audio_init.
 * Called after an audio_init, so the codec is written with its master clock running. A clip still
 * playing is cut. 1 when the codec took every write; 0 when it did not, the clock then left running
 * for another try. */
int audio_off(void);

#endif
