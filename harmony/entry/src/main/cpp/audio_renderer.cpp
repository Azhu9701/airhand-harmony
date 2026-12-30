#include "audio_renderer.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>

#include <hilog/log.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>
#include <opus.h>

namespace {

using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

// airhand-proto/src/media.rs and datagram.rs.
constexpr uint8_t kAudioKind = 3;
constexpr uint8_t kStartFlag = 1;
constexpr size_t kMinHeaderBytes = 24;
constexpr size_t kMaxPacketBytes = 1000 - 9 - 24 - 4;
constexpr int kSampleRate = 48000;
constexpr int kChannels = 2;
constexpr int kPacketFrames = 960;
constexpr size_t kPacketSamples = kPacketFrames * kChannels;
constexpr size_t kQueueSamples = 3 * kPacketSamples;
constexpr size_t kPrimeSamples = 2 * kPacketSamples;
constexpr uint32_t kLogDomain = 0xD002;
constexpr char kLogTag[] = "AirhandAudio";

uint32_t ReadSequence(const uint8_t* data)
{
    return static_cast<uint32_t>(data[4]) | (static_cast<uint32_t>(data[5]) << 8) |
           (static_cast<uint32_t>(data[6]) << 16) | (static_cast<uint32_t>(data[7]) << 24);
}

} // namespace

class AudioRenderer::Impl {
public:
    ~Impl() { reset(); }

    bool submit(const uint8_t* data, size_t size)
    {
        if (!data || size <= kMinHeaderBytes || size > kMaxPacketBytes || data[0] != kAudioKind) {
            return false;
        }
        const size_t headerSize = data[3];
        if (headerSize < kMinHeaderBytes || headerSize >= size) {
            return false;
        }
        const uint8_t* payload = data + headerSize;
        const auto payloadSize = static_cast<opus_int32>(size - headerSize);
        if (opus_packet_get_nb_samples(payload, payloadSize, kSampleRate) != kPacketFrames) {
            return false;
        }

        std::lock_guard lock(lifecycleMutex_);
        const auto now = Clock::now();
        const auto rendererError = rendererError_.exchange(AUDIOSTREAM_SUCCESS);
        if (rendererError != AUDIOSTREAM_SUCCESS) {
            logFault("OHAudio error callback", rendererError);
            clearQueue();
            releaseRenderer();
        }
        if (!renderer_ && now < retryAfter_) {
            return false;
        }
        if (!decoder_) {
            int error = OPUS_OK;
            decoder_ = opus_decoder_create(kSampleRate, kChannels, &error);
            if (!decoder_) {
                logFault("opus_decoder_create", error);
                retryAfter_ = now + 1s;
                return false;
            }
        }

        const uint32_t seq = ReadSequence(data);
        const bool start = (data[1] & kStartFlag) != 0;
        const uint32_t advance = seq - lastSequence_;
        const bool discontinuity = haveSequence_ && !start && advance > 2;
        if (haveSequence_ && !start) {
            if (advance == 0) {
                return false;
            }
            if (advance == 2) {
                // Keep the playback clock moving across a single dropped 20 ms packet.
                if (opus_decode(decoder_, nullptr, 0, decoded_.data(), kPacketFrames, 0) == kPacketFrames) {
                    enqueue(now);
                }
                lastSequence_ = seq - 1;
            } else if (discontinuity) {
                opus_decoder_ctl(decoder_, OPUS_RESET_STATE);
            }
        }

        if (opus_decode(decoder_, payload, payloadSize, decoded_.data(), kPacketFrames, 0) != kPacketFrames) {
            return false;
        }
        if (start || discontinuity) {
            clearQueue();
        }
        haveSequence_ = true;
        lastSequence_ = seq;
        enqueue(now);
        if (renderer_ || startRenderer()) {
            return true;
        }

        clearQueue();
        retryAfter_ = Clock::now() + 1s;
        return false;
    }

    void reset()
    {
        std::lock_guard lock(lifecycleMutex_);
        clearQueue();
        releaseRenderer();
        rendererError_.store(AUDIOSTREAM_SUCCESS);
        if (decoder_) {
            opus_decoder_destroy(decoder_);
            decoder_ = nullptr;
        }
        haveSequence_ = false;
        retryAfter_ = Clock::time_point::min();
    }

private:
    static void logFault(const char* operation, int error)
    {
        OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag, "%{public}s failed (%{public}d)", operation, error);
    }

    static OH_AudioData_Callback_Result writeData(OH_AudioRenderer*, void* userData, void* buffer, int32_t size)
    {
        if (!buffer || size <= 0) {
            return AUDIO_DATA_CALLBACK_RESULT_INVALID;
        }
        static_cast<Impl*>(userData)->fill(buffer, static_cast<size_t>(size));
        return AUDIO_DATA_CALLBACK_RESULT_VALID;
    }

    static void rendererError(OH_AudioRenderer*, void* userData, OH_AudioStream_Result error)
    {
        static_cast<Impl*>(userData)->rendererError_.store(error);
    }

    void fill(void* buffer, size_t bytes)
    {
        auto* out = static_cast<uint8_t*>(buffer);
        std::memset(out, 0, bytes);
        std::unique_lock lock(pcmMutex_, std::try_to_lock);
        if (!lock || queuedSamples_ == 0) {
            return;
        }
        if (priming_ && queuedSamples_ < kPrimeSamples && Clock::now() - primedAt_ < 20ms) {
            return;
        }

        const size_t wantedSamples = (bytes / (kChannels * sizeof(int16_t))) * kChannels;
        const size_t take = std::min(wantedSamples, queuedSamples_);
        const size_t first = std::min(take, kQueueSamples - readAt_);
        std::memcpy(out, pcm_.data() + readAt_, first * sizeof(int16_t));
        std::memcpy(out + first * sizeof(int16_t), pcm_.data(), (take - first) * sizeof(int16_t));
        readAt_ = (readAt_ + take) % kQueueSamples;
        queuedSamples_ -= take;
        priming_ = queuedSamples_ == 0;
    }

    void enqueue(Clock::time_point now)
    {
        std::lock_guard lock(pcmMutex_);
        if (queuedSamples_ == 0) {
            primedAt_ = now;
        }
        const size_t space = kQueueSamples - queuedSamples_;
        if (space < kPacketSamples) {
            const size_t drop = kPacketSamples - space;
            readAt_ = (readAt_ + drop) % kQueueSamples;
            queuedSamples_ -= drop;
        }
        const size_t writeAt = (readAt_ + queuedSamples_) % kQueueSamples;
        const size_t first = std::min(kPacketSamples, kQueueSamples - writeAt);
        std::copy_n(decoded_.data(), first, pcm_.data() + writeAt);
        std::copy_n(decoded_.data() + first, kPacketSamples - first, pcm_.data());
        queuedSamples_ += kPacketSamples;
    }

    void clearQueue()
    {
        std::lock_guard lock(pcmMutex_);
        readAt_ = 0;
        queuedSamples_ = 0;
        priming_ = true;
    }

    bool startRenderer()
    {
        return startRenderer(AUDIOSTREAM_LATENCY_MODE_FAST) || startRenderer(AUDIOSTREAM_LATENCY_MODE_NORMAL);
    }

    bool startRenderer(OH_AudioStream_LatencyMode latency)
    {
        OH_AudioStreamBuilder* builder = nullptr;
        const auto created = OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_RENDERER);
        if (created != AUDIOSTREAM_SUCCESS) {
            logFault("OH_AudioStreamBuilder_Create", created);
            return false;
        }
        const bool configured =
            OH_AudioStreamBuilder_SetSamplingRate(builder, kSampleRate) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetChannelCount(builder, kChannels) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_S16LE) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_MUSIC) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetRendererPrivacy(builder, AUDIO_STREAM_PRIVACY_TYPE_PRIVATE) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetLatencyMode(builder, latency) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, writeData, this) == AUDIOSTREAM_SUCCESS &&
            OH_AudioStreamBuilder_SetRendererErrorCallback(builder, rendererError, this) == AUDIOSTREAM_SUCCESS;
        if (!configured) {
            logFault("configure OHAudio renderer", AUDIOSTREAM_ERROR_INVALID_PARAM);
            OH_AudioStreamBuilder_Destroy(builder);
            return false;
        }
        const auto generated = OH_AudioStreamBuilder_GenerateRenderer(builder, &renderer_);
        OH_AudioStreamBuilder_Destroy(builder);
        if (generated != AUDIOSTREAM_SUCCESS) {
            logFault("OH_AudioStreamBuilder_GenerateRenderer", generated);
            releaseRenderer();
            return false;
        }
        const auto started = OH_AudioRenderer_Start(renderer_);
        if (started != AUDIOSTREAM_SUCCESS) {
            logFault("OH_AudioRenderer_Start", started);
            releaseRenderer();
            return false;
        }
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "Remote audio renderer started at 48000 Hz stereo");
        return true;
    }

    void releaseRenderer()
    {
        if (!renderer_) {
            return;
        }
        OH_AudioRenderer_Stop(renderer_);
        OH_AudioRenderer_Flush(renderer_);
        OH_AudioRenderer_Release(renderer_);
        renderer_ = nullptr;
        rendererError_.store(AUDIOSTREAM_SUCCESS);
    }

    // Control and decoding stay off the OHAudio callback thread.
    std::mutex lifecycleMutex_;
    OpusDecoder* decoder_ = nullptr;
    OH_AudioRenderer* renderer_ = nullptr;
    std::atomic<OH_AudioStream_Result> rendererError_{AUDIOSTREAM_SUCCESS};
    Clock::time_point retryAfter_ = Clock::time_point::min();
    bool haveSequence_ = false;
    uint32_t lastSequence_ = 0;
    std::array<int16_t, kPacketSamples> decoded_{};

    std::mutex pcmMutex_;
    std::array<int16_t, kQueueSamples> pcm_{};
    size_t readAt_ = 0;
    size_t queuedSamples_ = 0;
    bool priming_ = true;
    Clock::time_point primedAt_{};
};

AudioRenderer::AudioRenderer() : impl_(std::make_unique<Impl>()) {}
AudioRenderer::~AudioRenderer() = default;

bool AudioRenderer::submit(const uint8_t* data, size_t size)
{
    return impl_->submit(data, size);
}

void AudioRenderer::reset()
{
    impl_->reset();
}
