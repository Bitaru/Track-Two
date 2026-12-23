#include "RealtimeCore.h"

int64_t lab_channel_count(const AudioBufferList *list, size_t bytes) {
    const size_t header = offsetof(AudioBufferList, mBuffers);
    if (!list || bytes < header || list->mNumberBuffers > (bytes - header) / sizeof(AudioBuffer)) {
        return -1;
    }
    int64_t channels = 0;
    for (uint32_t i = 0; i < list->mNumberBuffers; ++i) {
        channels += list->mBuffers[i].mNumberChannels;
        if (channels > UINT32_MAX) return -1;
    }
    return channels;
}
