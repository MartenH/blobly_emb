/* STM32H735G-DK audio out: the codec's headphone output, the green jack (CN10).
 *
 * The codec is on I2C4 with the touch controller, so both calls are the display thread's: a
 * screen calls audio_init from ui_create and audio_play from ui_update. SAI1 drives the audio
 * pins (PF6..PF9), which the board shares with STMod+ pins 1-4, Pmod pins 1-4 and Arduino
 * D10-D13: nothing may be connected there on a node that calls audio_init. */
#ifndef BOARD_AUDIO_H
#define BOARD_AUDIO_H

#include <stdint.h>

#define AUDIO_HZ 16026u /* the sample rate a clip is played at */

/* audio_init: the codec and the audio interface brought up (about 0.4 s, slept); 1 when the codec
 * answered, 0 when it did not — audio_play then does nothing. */
int audio_init(void);

/* audio_play: play `n` (at most 65535) signed 16-bit mono samples, replacing a clip still
 * playing. Returns at once: `pcm` is read while it plays, so it stays valid (a const array), and
 * it ends in silence, since once it has played the interface repeats its last sample or sends 0. */
void audio_play(const int16_t *pcm, uint32_t n);

#endif
