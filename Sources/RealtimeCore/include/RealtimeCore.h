#pragma once
#include <CoreAudioTypes/CoreAudioTypes.h>
#include <stddef.h>
#include <stdint.h>

// IWYU pragma: begin_exports
#include "LabCapture.h"
#include "LabSilence.h"
#include "LabVoice.h"
#include "LabListening.h"
// IWYU pragma: end_exports

// Borrow aligned HAL storage for this call only. A negative result means malformed data.
int64_t lab_channel_count(const AudioBufferList *list, size_t bytes);
