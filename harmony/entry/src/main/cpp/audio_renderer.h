#ifndef AIRHAND_HARMONY_AUDIO_RENDERER_H
#define AIRHAND_HARMONY_AUDIO_RENDERER_H

#include <cstddef>
#include <cstdint>
#include <memory>

class AudioRenderer {
public:
    AudioRenderer();
    ~AudioRenderer();

    AudioRenderer(const AudioRenderer&) = delete;
    AudioRenderer& operator=(const AudioRenderer&) = delete;

    // Decodes a complete Airhand audio packet from the media worker.
    bool submit(const uint8_t* data, size_t size);
    // Call on mute or session teardown. Resume by submitting new packets.
    void reset();

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

#endif
