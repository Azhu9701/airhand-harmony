#ifndef AIRHAND_HARMONY_VIDEO_DECODER_H
#define AIRHAND_HARMONY_VIDEO_DECODER_H

#include <cstddef>
#include <cstdint>
#include <memory>

class VideoDecoder {
public:
    explicit VideoDecoder(uint64_t surfaceId);
    ~VideoDecoder();

    VideoDecoder(const VideoDecoder&) = delete;
    VideoDecoder& operator=(const VideoDecoder&) = delete;

    // Takes one complete Airhand video packet. The caller can ACK a true result.
    bool submit(const uint8_t* data, size_t size);

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};

#endif
