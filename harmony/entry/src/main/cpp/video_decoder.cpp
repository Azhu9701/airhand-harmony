#include "video_decoder.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <limits>
#include <mutex>
#include <utility>
#include <vector>

#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <native_window/external_window.h>

namespace {

// Airhand media header (crates/airhand-proto/src/media.rs).
constexpr size_t kHeaderSize = 24;
constexpr size_t kMaxPacketSize = 32 * 1024 * 1024;
constexpr size_t kMaxParameterSetsSize = 256 * 1024;
constexpr size_t kMaxInputSlots = 32;
constexpr auto kInputWait = std::chrono::milliseconds(40);
constexpr auto kStartupInputWait = std::chrono::milliseconds(100);
constexpr unsigned int kLogDomain = 0xD001;
constexpr char kLogTag[] = "AirhandVideo";
constexpr uint8_t kVideoPacket = 1;
constexpr uint8_t kKeyFrame = 1;
constexpr uint8_t kH264 = 0;
constexpr uint8_t kHevc = 1;

struct VideoFormat {
    uint8_t codec;
    uint16_t width;
    uint16_t height;
    uint8_t stream;

    bool operator==(const VideoFormat& other) const
    {
        return codec == other.codec && width == other.width && height == other.height && stream == other.stream;
    }
};

struct VideoPacket {
    VideoFormat format;
    bool key;
    int64_t pts;
    const uint8_t* data;
    size_t size;
};

uint16_t ReadU16(const uint8_t* bytes)
{
    return static_cast<uint16_t>(bytes[0] | (bytes[1] << 8));
}

bool ParsePacket(const uint8_t* data, size_t size, VideoPacket& packet)
{
    if (data == nullptr || size <= kHeaderSize || size > kMaxPacketSize || data[0] != kVideoPacket ||
        data[2] > kHevc || data[3] < kHeaderSize || data[3] >= size) {
        return false;
    }

    const uint16_t width = ReadU16(data + 8);
    const uint16_t height = ReadU16(data + 10);
    uint64_t pts = 0;
    for (unsigned int i = 0; i < 8; ++i) {
        pts |= static_cast<uint64_t>(data[16 + i]) << (8 * i);
    }
    if (width == 0 || height == 0 || pts > static_cast<uint64_t>(std::numeric_limits<int64_t>::max())) {
        return false;
    }

    const size_t header = data[3];
    packet = {{data[2], width, height, data[12]}, (data[1] & kKeyFrame) != 0,
        static_cast<int64_t>(pts), data + header, size - header};
    return true;
}

struct StartCode {
    size_t start;
    size_t nal;
};

StartCode FindStartCode(const uint8_t* data, size_t size, size_t offset)
{
    size_t zeroes = 0;
    for (size_t i = offset; i < size; ++i) {
        if (data[i] == 0) {
            ++zeroes;
            continue;
        }
        if (data[i] == 1 && zeroes >= 2) {
            return {i - zeroes, i + 1};
        }
        zeroes = 0;
    }
    return {size, size};
}

bool ReadAnnexB(const VideoPacket& packet, std::vector<uint8_t>& parameterSets)
{
    const StartCode first = FindStartCode(packet.data, packet.size, 0);
    const bool hevc = packet.format.codec == kHevc;
    const size_t nalHeaderSize = hevc ? 2 : 1;
    if (first.start != 0 || packet.size - first.nal < nalHeaderSize) {
        return false;
    }
    if (!packet.key) {
        return true;
    }

    // Normalize parameter set start codes for comparison across keyframes.
    constexpr std::array<uint8_t, 4> startCode{0, 0, 0, 1};
    unsigned int seenParameterSets = 0;
    bool hasPicture = false;
    for (size_t nal = first.nal; nal < packet.size;) {
        const StartCode next = FindStartCode(packet.data, packet.size, nal);
        if (next.start - nal < nalHeaderSize || (next.start != packet.size && next.nal == packet.size)) {
            return false;
        }
        const uint8_t byte = packet.data[nal];
        const int type = hevc ? (byte >> 1) & 0x3F : byte & 0x1F;
        hasPicture |= hevc ? type < 32 : (type >= 1 && type <= 5);
        const int parameter = type - (hevc ? 32 : 7);
        if (parameter >= 0 && parameter < (hevc ? 3 : 2)) {
            size_t end = next.start;
            while (end > nal + nalHeaderSize && packet.data[end - 1] == 0) {
                --end;
            }
            if (parameterSets.size() + startCode.size() + end - nal > kMaxParameterSetsSize) {
                return false;
            }
            seenParameterSets |= 1U << parameter;
            parameterSets.insert(parameterSets.end(), startCode.begin(), startCode.end());
            parameterSets.insert(parameterSets.end(), packet.data + nal, packet.data + end);
        }
        nal = next.nal;
    }
    const unsigned int required = hevc ? 0b111U : 0b11U;
    return hasPicture && (seenParameterSets == 0 || seenParameterSets == required);
}

void LogFault(const char* operation, int32_t error)
{
    OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag, "%{public}s failed (%{public}d)", operation, error);
}

} // namespace

class VideoDecoder::Impl {
public:
    explicit Impl(uint64_t surfaceId) : surfaceId_(surfaceId) {}

    ~Impl()
    {
        CloseCodec();
        if (window_ != nullptr) {
            OH_NativeWindow_DestroyNativeWindow(window_);
        }
    }

    bool Submit(const uint8_t* data, size_t size)
    {
        VideoPacket packet{};
        if (!ParsePacket(data, size, packet)) {
            return false;
        }

        std::lock_guard<std::mutex> submissions(submitMutex_);
        const bool sameFormat = (format_ == packet.format);
        std::vector<uint8_t> parameterSets;
        if (!ReadAnnexB(packet, parameterSets)) {
            if (sameFormat) {
                CloseCodec();
            }
            return false;
        }
        const bool changed = !sameFormat || (!parameterSets.empty() && parameterSets != parameterSets_);
        bool ready;
        {
            std::lock_guard<std::mutex> state(callbackMutex_);
            ready = codec_ != nullptr && !failed_;
        }
        if (changed || !ready) {
            CloseCodec();
            if (!packet.key) {
                return false;
            }
            if (parameterSets.empty() && (!sameFormat || parameterSets_.empty())) {
                return false;
            }
            if (!parameterSets.empty()) {
                parameterSets_ = std::move(parameterSets);
            }
            format_ = packet.format;
            if (!OpenCodec(packet) || !Push(parameterSets_.data(), parameterSets_.size(), packet.pts,
                AVCODEC_BUFFER_FLAGS_CODEC_DATA, kStartupInputWait)) {
                CloseCodec();
                return false;
            }
        }

        const uint32_t flags = packet.key ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : AVCODEC_BUFFER_FLAGS_NONE;
        if (!Push(packet.data, packet.size, packet.pts, flags, ready && !changed ? kInputWait : kStartupInputWait)) {
            CloseCodec();
            return false;
        }
        return true;
    }

private:
    struct InputBuffer {
        uint32_t index;
        OH_AVBuffer* buffer;
    };

    bool OpenCodec(const VideoPacket& packet)
    {
        if (window_ == nullptr) {
            OHNativeWindow* window = nullptr;
            const int32_t error = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId_, &window);
            if (error != 0 || window == nullptr) {
                LogFault("CreateNativeWindowFromSurfaceId", error);
                return false;
            }
            window_ = window;
        }
        const char* mime = format_.codec == kH264 ? OH_AVCODEC_MIMETYPE_VIDEO_AVC : OH_AVCODEC_MIMETYPE_VIDEO_HEVC;
        OH_AVCodec* codec = OH_VideoDecoder_CreateByMime(mime);
        if (codec == nullptr) {
            LogFault("CreateByMime", AV_ERR_UNKNOWN);
            return false;
        }
        {
            std::lock_guard<std::mutex> state(callbackMutex_);
            codec_ = codec;
            failed_ = false;
        }

        const std::unique_ptr<OH_AVFormat, decltype(&OH_AVFormat_Destroy)> format(
            OH_AVFormat_CreateVideoFormat(mime, format_.width, format_.height), OH_AVFormat_Destroy);
        if (format == nullptr) {
            LogFault("CreateVideoFormat", AV_ERR_NO_MEMORY);
            return false;
        }
        const uint64_t frameBytes = static_cast<uint64_t>(format_.width) * format_.height * 3 / 2;
        const uint64_t inputSize = std::min<uint64_t>(kMaxPacketSize, std::max<uint64_t>(frameBytes, packet.size * 2));
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_MAX_INPUT_SIZE, static_cast<int32_t>(inputSize));
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY, 1);

        const OH_AVCodecCallback callbacks{OnError, OnStreamChanged, OnInput, OnOutput};
        started_ = Check("RegisterCallback", OH_VideoDecoder_RegisterCallback(codec, callbacks, this)) &&
            Check("Configure", OH_VideoDecoder_Configure(codec, format.get())) &&
            Check("SetSurface", OH_VideoDecoder_SetSurface(codec, window_)) &&
            Check("Prepare", OH_VideoDecoder_Prepare(codec)) &&
            Check("Start", OH_VideoDecoder_Start(codec));
        return started_;
    }

    void CloseCodec()
    {
        OH_AVCodec* codec;
        {
            std::unique_lock<std::mutex> state(callbackMutex_);
            codec = std::exchange(codec_, nullptr);
            inputCount_ = 0;
            // Prevent new renders and let in-flight calls finish before Stop invalidates their buffers.
            stateChanged_.wait(state, [this] { return rendering_ == 0; });
        }
        if (codec != nullptr) {
            if (std::exchange(started_, false)) {
                OH_VideoDecoder_Stop(codec);
            }
            // Stop/Destroy can dispatch callbacks and wait for them before returning.
            // The callback context therefore stays alive through both calls.
            Check("Destroy", OH_VideoDecoder_Destroy(codec));
        }
    }

    bool Push(const uint8_t* data, size_t size, int64_t pts, uint32_t flags, std::chrono::milliseconds timeout)
    {
        InputBuffer input;
        OH_AVCodec* codec;
        {
            std::unique_lock<std::mutex> state(callbackMutex_);
            if (!stateChanged_.wait_for(state, timeout, [this] { return failed_ || inputCount_ != 0; }) || failed_) {
                return false;
            }
            input = inputs_[--inputCount_];
            codec = codec_;
        }
        const int32_t capacity = OH_AVBuffer_GetCapacity(input.buffer);
        uint8_t* destination = OH_AVBuffer_GetAddr(input.buffer);
        if (capacity <= 0 || destination == nullptr || size > static_cast<size_t>(capacity)) {
            LogFault("Input buffer capacity", capacity);
            return false;
        }
        std::memcpy(destination, data, size);
        const OH_AVCodecBufferAttr attributes{pts, static_cast<int32_t>(size), 0, flags};
        return Check("SetBufferAttr", OH_AVBuffer_SetBufferAttr(input.buffer, &attributes)) &&
            Check("PushInputBuffer", OH_VideoDecoder_PushInputBuffer(codec, input.index));
    }

    static bool Check(const char* operation, OH_AVErrCode error)
    {
        if (error == AV_ERR_OK) {
            return true;
        }
        LogFault(operation, error);
        return false;
    }

    static void OnError(OH_AVCodec* codec, int32_t error, void* context)
    {
        auto& self = *static_cast<Impl*>(context);
        {
            std::lock_guard<std::mutex> state(self.callbackMutex_);
            if (self.codec_ != codec) {
                return;
            }
            self.failed_ = true;
        }
        self.stateChanged_.notify_all();
        LogFault("Decoder callback", error);
    }

    static void OnStreamChanged(OH_AVCodec*, OH_AVFormat*, void*) {}

    static void OnInput(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* context)
    {
        auto& self = *static_cast<Impl*>(context);
        {
            std::lock_guard<std::mutex> state(self.callbackMutex_);
            if (self.codec_ != codec || self.failed_) {
                return;
            }
            if (buffer == nullptr || self.inputCount_ == self.inputs_.size()) {
                self.failed_ = true;
            } else {
                self.inputs_[self.inputCount_++] = {index, buffer};
            }
        }
        self.stateChanged_.notify_all();
    }

    static void OnOutput(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* context)
    {
        auto& self = *static_cast<Impl*>(context);
        {
            std::lock_guard<std::mutex> state(self.callbackMutex_);
            if (self.codec_ != codec || self.failed_) {
                return;
            }
            ++self.rendering_;
        }

        OH_AVCodecBufferAttr attributes{};
        const bool render = buffer == nullptr || OH_AVBuffer_GetBufferAttr(buffer, &attributes) != AV_ERR_OK ||
            (attributes.flags & (AVCODEC_BUFFER_FLAGS_EOS | AVCODEC_BUFFER_FLAGS_CODEC_DATA)) == 0;
        const bool ok = render ? Check("RenderOutputBuffer", OH_VideoDecoder_RenderOutputBuffer(codec, index)) :
            Check("FreeOutputBuffer", OH_VideoDecoder_FreeOutputBuffer(codec, index));
        {
            std::lock_guard<std::mutex> state(self.callbackMutex_);
            --self.rendering_;
            self.failed_ |= !ok;
        }
        self.stateChanged_.notify_all();
    }

    const uint64_t surfaceId_;
    OHNativeWindow* window_ = nullptr;
    std::mutex submitMutex_;
    VideoFormat format_{};
    std::vector<uint8_t> parameterSets_;
    bool started_ = false;

    std::mutex callbackMutex_;
    std::condition_variable stateChanged_;
    OH_AVCodec* codec_ = nullptr;
    bool failed_ = false;
    size_t rendering_ = 0;
    size_t inputCount_ = 0;
    std::array<InputBuffer, kMaxInputSlots> inputs_{};
};

VideoDecoder::VideoDecoder(uint64_t surfaceId) : impl_(std::make_unique<Impl>(surfaceId)) {}

VideoDecoder::~VideoDecoder() = default;

bool VideoDecoder::submit(const uint8_t* data, size_t size)
{
    return impl_->Submit(data, size);
}
