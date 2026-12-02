#include "host_capture.h"

#include "airhand.h"

#include <algorithm>
#include <atomic>
#include <charconv>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <dlfcn.h>
#include <memory>
#include <mutex>
#include <new>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcapability.h>
#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avscreen_capture.h>
#include <native_window/external_window.h>
#include <window_manager/oh_display_manager.h>

namespace {
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;
using Bytes = std::span<const uint8_t>;
using Format = std::unique_ptr<OH_AVFormat, decltype(&OH_AVFormat_Destroy)>;

constexpr int32_t kFps = 30;
constexpr int32_t kShortEdge = 720;
constexpr int64_t kInitialBitrate = 3'000'000;
constexpr int64_t kMaxHandle = 9'007'199'254'740'991LL;
constexpr size_t kQueueSize = 4;
constexpr size_t kMaxPacket = 4 * 1024 * 1024;
constexpr size_t kMaxNalUnits = 256;
constexpr uint32_t kOutputClosed = 1u << 31;
constexpr int32_t kH264 = 0;
constexpr int32_t kKeyFrame = 1;
constexpr int32_t kParameterSets = 2;

bool Check(const char* operation, int32_t result)
{
    if (result == 0) return true;
    OH_LOG_Print(LOG_APP, LOG_WARN, 0x0000, "AirhandCapture", "%{public}s failed (%{public}d)", operation, result);
    return false;
}

struct DisplayGeometry {
    uint64_t id = UINT64_MAX;
    int32_t width = 0;
    int32_t height = 0;
    NativeDisplayManager_Rotation rotation{};

    bool operator==(const DisplayGeometry&) const = default;
};

DisplayGeometry DefaultDisplay()
{
    uint64_t id = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&id) != DISPLAY_MANAGER_OK || id > UINT32_MAX) return {};
    NativeDisplayManager_DisplayInfo* info = nullptr;
    if (OH_NativeDisplayManager_CreateDisplayById(static_cast<uint32_t>(id), &info) != DISPLAY_MANAGER_OK || !info) {
        return {};
    }
    const DisplayGeometry result{info->id, info->width, info->height, info->rotation};
    const bool valid = info->isAlive && result.id == id && result.width > 0 && result.height > 0;
    OH_NativeDisplayManager_DestroyDisplay(info);
    return valid ? result : DisplayGeometry{};
}

// These public API 22 and 24 entry points are only required on the sharing path.
class CaptureExtensions {
public:
    using SetPickerMode = OH_AVSCREEN_CAPTURE_ErrCode (*)(OH_AVScreenCapture*, OH_CapturePickerMode);
    using SetPrivacyCallback = OH_AVSCREEN_CAPTURE_ErrCode (*)(OH_AVScreenCapture*,
        OH_AVScreenCapture_OnPrivacyProtect, void*);
    using GetDisplayIds = OH_AVSCREEN_CAPTURE_ErrCode (*)(OH_AVScreenCapture_UserSelectionInfo*, uint64_t**, size_t*);

    ~CaptureExtensions()
    {
        if (library_) dlclose(library_);
    }

    bool Load()
    {
        library_ = dlopen("libnative_avscreen_capture.so", RTLD_NOW | RTLD_LOCAL);
        if (!library_) return false;
        setPickerMode = reinterpret_cast<SetPickerMode>(dlsym(library_, "OH_AVScreenCapture_SetPickerMode"));
        setPrivacyCallback = reinterpret_cast<SetPrivacyCallback>(dlsym(library_, "OH_AVScreenCapture_SetPrivacyProtectCallback"));
        getDisplayIds = reinterpret_cast<GetDisplayIds>(dlsym(library_, "OH_AVScreenCapture_GetMultiDisplayIdsSelected"));
        return setPickerMode && setPrivacyCallback && getDisplayIds;
    }

    SetPickerMode setPickerMode = nullptr;
    SetPrivacyCallback setPrivacyCallback = nullptr;
    GetDisplayIds getDisplayIds = nullptr;

private:
    void* library_ = nullptr;
};

struct StartCode { size_t offset; size_t size; };

StartCode FindStartCode(Bytes bytes, size_t from)
{
    for (size_t i = from; i + 2 < bytes.size(); ++i) {
        if (bytes[i] != 0 || bytes[i + 1] != 0) continue;
        if (bytes[i + 2] == 1) return {i, 3};
        if (i + 3 < bytes.size() && bytes[i + 2] == 0 && bytes[i + 3] == 1) return {i, 4};
    }
    return {bytes.size(), 0};
}

bool AddNal(std::vector<Bytes>& nals, Bytes nal)
{
    if (nal.empty() || (nal.front() & 0x80) != 0 || (nal.front() & 0x1f) == 0 || nals.size() >= kMaxNalUnits) {
        return false;
    }
    nals.push_back(nal);
    return true;
}

bool ReadSizedNal(Bytes bytes, size_t prefixBytes, size_t& offset, std::vector<Bytes>& nals)
{
    if (bytes.size() - offset < prefixBytes) return false;
    size_t size = 0;
    for (size_t i = 0; i < prefixBytes; ++i) size = (size << 8) | bytes[offset++];
    if (bytes.size() - offset < size || !AddNal(nals, bytes.subspan(offset, size))) return false;
    offset += size;
    return true;
}

bool ReadAvcConfig(Bytes bytes, size_t& lengthSize, std::vector<Bytes>& nals)
{
    if (bytes.size() < 7 || bytes[0] != 1 || (bytes[4] & 0xfc) != 0xfc || (bytes[5] & 0xe0) != 0xe0) return false;
    size_t offset = 6;
    const size_t sps = bytes[5] & 0x1f;
    for (size_t i = 0; i < sps; ++i) {
        if (!ReadSizedNal(bytes, 2, offset, nals) || (nals.back().front() & 0x1f) != 7) return false;
    }
    if (offset == bytes.size()) return false;
    const size_t pps = bytes[offset++];
    for (size_t i = 0; i < pps; ++i) {
        if (!ReadSizedNal(bytes, 2, offset, nals) || (nals.back().front() & 0x1f) != 8) return false;
    }
    if (sps == 0 || pps == 0) return false;
    lengthSize = (bytes[4] & 3) + 1;
    return true;
}

bool ReadLengthPrefixed(Bytes bytes, size_t lengthSize, std::vector<Bytes>& nals)
{
    nals.clear();
    size_t offset = 0;
    while (offset < bytes.size()) {
        if (!ReadSizedNal(bytes, lengthSize, offset, nals)) return false;
    }
    return !nals.empty();
}

bool ReadAnnexB(Bytes bytes, std::vector<Bytes>& nals)
{
    nals.clear();
    auto start = FindStartCode(bytes, 0);
    if (start.size == 0 || !std::all_of(bytes.begin(), bytes.begin() + start.offset, [](uint8_t b) { return b == 0; })) {
        return false;
    }
    while (start.size != 0) {
        const size_t from = start.offset + start.size;
        start = FindStartCode(bytes, from);
        size_t end = start.offset;
        while (end > from && bytes[end - 1] == 0) --end;
        if (!AddNal(nals, bytes.subspan(from, end - from))) return false;
    }
    return !nals.empty();
}

bool ReadNals(Bytes bytes, bool config, size_t& lengthSize, std::vector<Bytes>& nals)
{
    if (config && ReadAvcConfig(bytes, lengthSize, nals)) return true;
    // An AVC length in the 256–511 range can look like a three-byte start code.
    if (lengthSize && ReadLengthPrefixed(bytes, lengthSize, nals)) return true;
    if (ReadAnnexB(bytes, nals)) return true;
    if (lengthSize || !ReadLengthPrefixed(bytes, 4, nals)) return false;
    lengthSize = 4;
    return true;
}

void AppendNal(std::vector<uint8_t>& out, Bytes nal)
{
    out.insert(out.end(), {0, 0, 0, 1});
    out.insert(out.end(), nal.begin(), nal.end());
}

enum class EndReason {
    Running, Stopped, Denied, Interrupted, Paused, Protected, ChangedSource, ChangedDisplay, CaptureError, EncoderError,
};

const char* EndEvent(EndReason reason)
{
    switch (reason) {
        case EndReason::Stopped: return R"({"type":"stopped","detail":"Screen sharing ended"})";
        case EndReason::Denied: return R"({"type":"stopped","detail":"System screen sharing was declined"})";
        case EndReason::Interrupted: return R"({"type":"stopped","detail":"System screen sharing was interrupted"})";
        case EndReason::Paused: return R"({"type":"paused","detail":"System screen sharing was paused"})";
        case EndReason::Protected: return R"({"type":"paused","detail":"Protected screen content or privacy settings changed"})";
        case EndReason::ChangedSource: return R"({"type":"error","detail":"Capture source is no longer the whole default display"})";
        case EndReason::ChangedDisplay: return R"({"type":"error","detail":"Default display geometry changed"})";
        case EndReason::CaptureError: return R"({"type":"error","detail":"System screen capture failed"})";
        case EndReason::EncoderError: return R"({"type":"error","detail":"H.264 hardware encoder failed"})";
        case EndReason::Running: return "";
    }
    return "";
}

struct EncodedPacket {
    std::vector<uint8_t> bytes;
    int64_t pts = 0;
    uint32_t flags = 0;
    uint64_t continuity = 0;
    bool granted = false;
};

class HostCapture;
std::mutex captureSlotMutex;
std::shared_ptr<HostCapture> captureSlot;
int64_t nextCaptureId = 1;
std::shared_ptr<HostCapture> FindCapture(void* token);

class HostCapture {
public:
    explicit HostCapture(int64_t id) : id(id) {}

    const int64_t id;

    const char* Start(int32_t requestedWidth, int32_t requestedHeight)
    {
        if (!extensions_.Load()) return "Screen sharing requires HarmonyOS API 24 or newer";
        display_ = DefaultDisplay();
        if (display_.width != requestedWidth || display_.height != requestedHeight) {
            return "The current default display does not match the requested size";
        }
        if (!StartEncoder()) return "Unable to start a compatible H.264 hardware encoder";
        if (!ConfigureCapture()) return "Unable to configure capture of the whole default display";
        if (!AddDisplayListeners()) return "Unable to monitor default display changes";
        if (!Check("StartScreenCaptureWithSurface", OH_AVScreenCapture_StartScreenCaptureWithSurface(capture_, window_))) {
            return "Unable to start system screen sharing";
        }
        captureRequested_ = true;
        thread_ = std::thread(&HostCapture::Run, this);
        return nullptr;
    }

    void Stop()
    {
        End(EndReason::Stopped);
        if (thread_.joinable()) thread_.join();
        else CloseMedia();
    }

    bool Active() const
    {
        return ready_.load() && Granted();
    }

    bool Bind(int64_t handle)
    {
        if (!Active()) return false;
        int64_t previous = 0;
        const bool bound = host_.compare_exchange_strong(previous, handle) || previous == handle;
        wake_.notify_one();
        return bound;
    }

    std::string Poll()
    {
        const auto end = end_.load();
        if (end != EndReason::Running && !reportedEnd_) {
            reportedEnd_ = true;
            return EndEvent(end);
        }
        if (Active() && !reportedStart_) {
            reportedStart_ = true;
            return std::string(R"({"type":"started","width":)") + std::to_string(width_) +
                R"(,"height":)" + std::to_string(height_) + "}";
        }
        return {};
    }

    static void DisplayChanged(uint64_t)
    {
        const auto self = FindCapture(nullptr);
        if (!self) return;
        self->displayVersion_.fetch_add(1);
        self->LoseContinuity();
    }

    static void FoldChanged(NativeDisplayManager_FoldDisplayMode)
    {
        if (const auto self = FindCapture(nullptr)) self->End(EndReason::ChangedDisplay);
    }

private:
    enum Grant : uint32_t { SystemStarted = 1, UserSelected = 2, DisplaySelected = 4, All = 7 };

    void* Token() const { return reinterpret_cast<void*>(static_cast<uintptr_t>(id)); }

    bool Granted() const
    {
        return grant_.load() == Grant::All && checkedDisplayVersion_.load() == displayVersion_.load() &&
            end_.load() == EndReason::Running;
    }

    void End(EndReason reason)
    {
        auto running = EndReason::Running;
        if (end_.compare_exchange_strong(running, reason)) wake_.notify_one();
    }

    void MarkGranted(Grant part)
    {
        if ((grant_.fetch_or(part) & part) != 0) End(EndReason::ChangedSource);
        wake_.notify_one();
    }

    void LoseContinuity()
    {
        continuity_.fetch_add(1);
        wake_.notify_one();
    }

    bool AddDisplayListeners()
    {
        watchingDisplay_ = OH_NativeDisplayManager_RegisterDisplayChangeListener(DisplayChanged, &displayListener_) ==
            DISPLAY_MANAGER_OK;
        if (!watchingDisplay_) return false;
        if (!OH_NativeDisplayManager_IsFoldable()) return true;
        watchingFold_ = OH_NativeDisplayManager_RegisterFoldDisplayModeChangeListener(FoldChanged, &foldListener_) ==
            DISPLAY_MANAGER_OK;
        return watchingFold_;
    }

    bool ChooseSize(OH_AVCapability* capability)
    {
        int32_t alignWidth = 0;
        int32_t alignHeight = 0;
        if (OH_AVCapability_GetVideoWidthAlignment(capability, &alignWidth) != AV_ERR_OK ||
            OH_AVCapability_GetVideoHeightAlignment(capability, &alignHeight) != AV_ERR_OK ||
            alignWidth <= 0 || alignHeight <= 0) return false;
        const int32_t displayShortEdge = std::min(display_.width, display_.height);
        for (int32_t shortEdge = std::min(displayShortEdge, kShortEdge); shortEdge >= 160; shortEdge -= 16) {
            const auto w = static_cast<int32_t>(static_cast<int64_t>(display_.width) * shortEdge / displayShortEdge);
            const auto h = static_cast<int32_t>(static_cast<int64_t>(display_.height) * shortEdge / displayShortEdge);
            width_ = w - w % alignWidth;
            height_ = h - h % alignHeight;
            if (width_ > 0 && height_ > 0 && width_ <= UINT16_MAX && height_ <= UINT16_MAX &&
                OH_AVCapability_AreVideoSizeAndFrameRateSupported(capability, width_, height_, kFps)) return true;
        }
        return false;
    }

    bool StartEncoder()
    {
        auto* capability = OH_AVCodec_GetCapabilityByCategory(OH_AVCODEC_MIMETYPE_VIDEO_AVC, true, HARDWARE);
        if (!capability || !ChooseSize(capability)) return false;
        const char* name = OH_AVCapability_GetName(capability);
        if (!name) return false;
        encoder_ = OH_VideoEncoder_CreateByName(name);
        const Format format(OH_AVFormat_Create(), OH_AVFormat_Destroy);
        if (!encoder_ || !format) return false;

        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_WIDTH, width_);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_HEIGHT, height_);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
        OH_AVFormat_SetDoubleValue(format.get(), OH_MD_KEY_FRAME_RATE, kFps);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, BITRATE_MODE_CBR);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_I_FRAME_INTERVAL, 1000);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENCODER_ENABLE_B_FRAME, 0);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY, 1);
        // Keep a static screen able to produce a requested IDR for a new viewer.
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENCODER_REPEAT_PREVIOUS_FRAME_AFTER, 200);
        OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_VIDEO_ENCODER_REPEAT_PREVIOUS_MAX_COUNT, -1);
        if (OH_AVCapability_GetEncoderBitrateRange(capability, &bitrateRange_) != AV_ERR_OK ||
            bitrateRange_.minVal <= 0 || bitrateRange_.maxVal < bitrateRange_.minVal) return false;
        const auto bitrate = std::clamp<int64_t>(kInitialBitrate, bitrateRange_.minVal, bitrateRange_.maxVal);
        OH_AVFormat_SetLongValue(format.get(), OH_MD_KEY_BITRATE, bitrate);

        const OH_AVCodecCallback callbacks{EncoderError, EncoderFormatChanged, IgnoreInput, EncoderOutput};
        if (!Check("Register encoder callbacks", OH_VideoEncoder_RegisterCallback(encoder_, callbacks, Token())) ||
            !Check("Configure encoder", OH_VideoEncoder_Configure(encoder_, format.get())) ||
            !Check("Get encoder surface", OH_VideoEncoder_GetSurface(encoder_, &window_)) ||
            !Check("Prepare encoder", OH_VideoEncoder_Prepare(encoder_))) return false;
        outputUsers_.store(0);
        encoderStarted_ = Check("Start encoder", OH_VideoEncoder_Start(encoder_));
        return encoderStarted_;
    }

    bool ConfigureCapture()
    {
        capture_ = OH_AVScreenCapture_Create();
        const std::unique_ptr<OH_AVScreenCapture_CaptureStrategy, decltype(&OH_AVScreenCapture_ReleaseCaptureStrategy)>
            strategy(OH_AVScreenCapture_CreateCaptureStrategy(), OH_AVScreenCapture_ReleaseCaptureStrategy);
        if (!capture_ || !strategy) return false;

        OH_AVScreenCaptureConfig config{};
        config.captureMode = OH_CAPTURE_SPECIFIED_SCREEN;
        config.dataType = OH_ORIGINAL_STREAM;
        config.videoInfo.videoCapInfo.displayId = display_.id;
        config.videoInfo.videoCapInfo.videoFrameWidth = width_;
        config.videoInfo.videoCapInfo.videoFrameHeight = height_;
        config.videoInfo.videoCapInfo.videoSource = OH_VIDEO_SOURCE_SURFACE_RGBA;
        // No capture area is set. With a verified full-display source, fill mode maps every edge to the video edge.
        return Check("Init capture", OH_AVScreenCapture_Init(capture_, config)) &&
            Check("Disable capture microphone", OH_AVScreenCapture_SetMicrophoneEnabled(capture_, false)) &&
            Check("Set state callback", OH_AVScreenCapture_SetStateCallback(capture_, CaptureState, Token())) &&
            Check("Set error callback", OH_AVScreenCapture_SetErrorCallback(capture_, CaptureError, Token())) &&
            Check("Set content callback", OH_AVScreenCapture_SetCaptureContentChangedCallback(capture_, ContentChanged, Token())) &&
            Check("Set picker callback", OH_AVScreenCapture_SetSelectionCallback(capture_, UserSelection, Token())) &&
            Check("Set display callback", OH_AVScreenCapture_SetDisplayCallback(capture_, SelectedDisplay, Token())) &&
            Check("Set privacy callback", extensions_.setPrivacyCallback(capture_, PrivacyChanged, Token())) &&
            Check("Set screen-only picker", extensions_.setPickerMode(capture_, OH_CAPTURE_PICKER_MODE_SCREEN_ONLY)) &&
            Check("Enable system picker", OH_AVScreenCapture_StrategyForPickerPopUp(strategy.get(), true)) &&
            Check("Set entire-frame protection", OH_AVScreenCapture_StrategyForPrivacyMaskMode(strategy.get(), 0)) &&
            Check("Set full-frame scaling", OH_AVScreenCapture_StrategyForFillMode(strategy.get(), OH_SCREENCAPTURE_FILLMODE_SCALE_TO_FILL)) &&
            Check("Apply capture strategy", OH_AVScreenCapture_SetCaptureStrategy(capture_, strategy.get())) &&
            Check("Keep canvas upright", OH_AVScreenCapture_SetCanvasRotation(capture_, true));
    }

    void CloseMedia()
    {
        if (watchingFold_) OH_NativeDisplayManager_UnregisterFoldDisplayModeChangeListener(foldListener_);
        if (watchingDisplay_) OH_NativeDisplayManager_UnregisterDisplayChangeListener(displayListener_);
        if (capture_) {
            if (captureRequested_) OH_AVScreenCapture_StopScreenCapture(capture_);
            OH_AVScreenCapture_Release(std::exchange(capture_, nullptr));
        }
        if (encoder_) {
            // Stop invalidates the buffers. First prevent new callback access and finish buffers already borrowed.
            auto count = outputUsers_.fetch_or(kOutputClosed) | kOutputClosed;
            while (count != kOutputClosed) {
                outputUsers_.wait(count);
                count = outputUsers_.load();
            }
            if (encoderStarted_) OH_VideoEncoder_Stop(encoder_);
            OH_VideoEncoder_Destroy(std::exchange(encoder_, nullptr));
        }
        if (window_) OH_NativeWindow_DestroyNativeWindow(std::exchange(window_, nullptr));
    }

    static void CaptureState(OH_AVScreenCapture*, OH_AVScreenCaptureStateCode state, void* token)
    {
        const auto self = FindCapture(token);
        if (!self) return;
        switch (state) {
            case OH_SCREEN_CAPTURE_STATE_STARTED: self->MarkGranted(SystemStarted); break;
            case OH_SCREEN_CAPTURE_STATE_CANCELED: self->End(EndReason::Denied); break;
            case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_USER: self->End(EndReason::Stopped); break;
            case OH_SCREEN_CAPTURE_STATE_INTERRUPTED_BY_OTHER:
            case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_CALL:
            case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_USER_SWITCHES: self->End(EndReason::Interrupted); break;
            case OH_SCREEN_CAPTURE_STATE_ENTER_PRIVATE_SCENE:
            case OH_SCREEN_CAPTURE_STATE_EXIT_PRIVATE_SCENE: self->End(EndReason::Protected); break;
            case OH_SCREEN_CAPTURE_STATE_PAUSED_BY_USER:
            case OH_SCREEN_CAPTURE_STATE_PAUSED_BY_APP:
            case OH_SCREEN_CAPTURE_STATE_RESUMED_BY_USER:
            case OH_SCREEN_CAPTURE_STATE_RESUMED_BY_APP: self->End(EndReason::Paused); break;
            case OH_SCREEN_CAPTURE_STATE_MIC_UNAVAILABLE:
            case OH_SCREEN_CAPTURE_STATE_MIC_MUTED_BY_USER:
            case OH_SCREEN_CAPTURE_STATE_MIC_UNMUTED_BY_USER: break;
            default: self->End(EndReason::Interrupted); break;
        }
    }

    static void CaptureError(OH_AVScreenCapture*, int32_t error, void* token)
    {
        if (const auto self = FindCapture(token)) self->End(EndReason::CaptureError);
        Check("Screen capture callback", error);
    }

    static void ContentChanged(OH_AVScreenCapture*, OH_AVScreenCaptureContentChangedEvent, OH_Rect*, void* token)
    {
        // A content-rect event is unexpected for the unchanged full-display mirror.
        if (const auto self = FindCapture(token)) self->End(EndReason::ChangedSource);
    }

    static void UserSelection(OH_AVScreenCapture*, OH_AVScreenCapture_UserSelectionInfo* selection, void* token)
    {
        const auto self = FindCapture(token);
        if (!self) return;
        constexpr int32_t screenSelection = 0; // OH_AVScreenCapture_GetCaptureTypeSelected
        int32_t type = -1;
        uint64_t* ids = nullptr;
        size_t count = 0;
        if (!selection || OH_AVScreenCapture_GetCaptureTypeSelected(selection, &type) != AV_SCREEN_CAPTURE_ERR_OK ||
            type != screenSelection || self->extensions_.getDisplayIds(selection, &ids, &count) != AV_SCREEN_CAPTURE_ERR_OK ||
            count != 1 || !ids || ids[0] != self->display_.id) {
            self->End(EndReason::ChangedSource);
            return;
        }
        self->MarkGranted(UserSelected);
    }

    static void SelectedDisplay(OH_AVScreenCapture*, uint64_t id, void* token)
    {
        const auto self = FindCapture(token);
        if (!self) return;
        if (id != self->display_.id) self->End(EndReason::ChangedSource);
        else self->MarkGranted(DisplaySelected);
    }

    static void PrivacyChanged(OH_AVScreenCapture*, OH_PrivacyProtectInfo* privacy, void* token)
    {
        // These fields describe whether protections are enabled. Private-scene entry has its own state event.
        if (privacy && privacy->systemWindowProtection && privacy->sensitiveAppProtection) return;
        if (const auto self = FindCapture(token)) self->End(EndReason::Protected);
    }

    static void EncoderError(OH_AVCodec*, int32_t error, void* token)
    {
        if (const auto self = FindCapture(token)) self->End(EndReason::EncoderError);
        Check("Encoder callback", error);
    }

    static void EncoderFormatChanged(OH_AVCodec*, OH_AVFormat* format, void* token)
    {
        const auto self = FindCapture(token);
        if (!self || !format) return;
        int32_t width = 0;
        int32_t height = 0;
        if ((OH_AVFormat_GetIntValue(format, OH_MD_KEY_WIDTH, &width) && width != self->width_) ||
            (OH_AVFormat_GetIntValue(format, OH_MD_KEY_HEIGHT, &height) && height != self->height_)) {
            self->End(EndReason::EncoderError);
        }
    }

    static void IgnoreInput(OH_AVCodec*, uint32_t, OH_AVBuffer*, void*) {}

    static void EncoderOutput(OH_AVCodec* encoder, uint32_t index, OH_AVBuffer* buffer, void* token)
    {
        const auto self = FindCapture(token);
        if (!self) return;
        auto count = self->outputUsers_.load();
        do {
            if (count & kOutputClosed) return;
        } while (!self->outputUsers_.compare_exchange_weak(count, count + 1));

        try {
            self->QueueOutput(buffer);
        } catch (...) {
            self->End(EndReason::EncoderError);
        }
        if (OH_VideoEncoder_FreeOutputBuffer(encoder, index) != AV_ERR_OK) self->End(EndReason::EncoderError);
        if (self->outputUsers_.fetch_sub(1) == (kOutputClosed | 1)) self->outputUsers_.notify_one();
    }

    void QueueOutput(OH_AVBuffer* buffer)
    {
        if (end_.load() != EndReason::Running) return;
        OH_AVCodecBufferAttr attr{};
        if (!buffer || OH_AVBuffer_GetBufferAttr(buffer, &attr) != AV_ERR_OK ||
            (attr.flags & (AVCODEC_BUFFER_FLAGS_INCOMPLETE_FRAME | AVCODEC_BUFFER_FLAGS_EOS))) {
            End(EndReason::EncoderError);
            return;
        }
        const auto continuity = continuity_.load();
        const bool granted = Granted();
        if ((!granted && !(attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA)) || attr.size == 0) return;
        if (attr.flags & AVCODEC_BUFFER_FLAGS_DISCARD) {
            LoseContinuity();
            return;
        }
        const int32_t capacity = OH_AVBuffer_GetCapacity(buffer);
        const uint8_t* data = OH_AVBuffer_GetAddr(buffer);
        if (!data || attr.size < 0 || attr.offset < 0 || attr.offset > capacity || attr.size > capacity - attr.offset ||
            static_cast<size_t>(attr.size) > kMaxPacket) {
            End(EndReason::EncoderError);
            return;
        }
        std::unique_lock lock(queueMutex_, std::try_to_lock);
        if (!lock || queue_.size() >= kQueueSize) {
            LoseContinuity();
            return;
        }
        queue_.push_back({std::vector<uint8_t>(data + attr.offset, data + attr.offset + attr.size),
            attr.pts, attr.flags, continuity, granted});
        wake_.notify_one();
    }

    void CheckDisplay()
    {
        const auto version = displayVersion_.load();
        const auto now = Clock::now();
        if (version == checkedDisplayVersion_.load() && now < nextDisplayCheck_) return;
        nextDisplayCheck_ = now + 250ms;
        if (DefaultDisplay() != display_) {
            End(EndReason::ChangedDisplay);
            return;
        }
        checkedDisplayVersion_.store(version);
    }

    void ReadParameterSets(const std::vector<Bytes>& nals)
    {
        std::vector<uint8_t> sps;
        std::vector<uint8_t> pps;
        for (const auto nal : nals) {
            const uint8_t type = nal.front() & 0x1f;
            if (type == 7) AppendNal(sps, nal);
            if (type == 8) AppendNal(pps, nal);
        }
        if (!sps.empty()) sps_ = std::move(sps);
        if (!pps.empty()) pps_ = std::move(pps);
    }

    bool ReadEncoderDescription()
    {
        const Format format(OH_VideoEncoder_GetOutputDescription(encoder_), OH_AVFormat_Destroy);
        int32_t width = 0;
        int32_t height = 0;
        if (!format || !OH_AVFormat_GetIntValue(format.get(), OH_MD_KEY_WIDTH, &width) ||
            !OH_AVFormat_GetIntValue(format.get(), OH_MD_KEY_HEIGHT, &height) || width != width_ || height != height_) {
            return false;
        }
        if (sps_.empty() || pps_.empty()) {
            uint8_t* data = nullptr;
            size_t size = 0;
            std::vector<Bytes> nals;
            if (OH_AVFormat_GetBuffer(format.get(), OH_MD_KEY_CODEC_CONFIG, &data, &size) && data && size <= kMaxPacket &&
                ReadNals(Bytes(data, size), true, lengthSize_, nals)) ReadParameterSets(nals);
        }
        return true;
    }

    void Forward(const EncodedPacket& packet)
    {
        std::vector<Bytes> nals;
        if (!ReadNals(packet.bytes, packet.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA, lengthSize_, nals)) {
            End(EndReason::EncoderError);
            return;
        }
        ReadParameterSets(nals);
        if (!packet.granted || !Granted() || packet.continuity != continuity_.load()) return;
        const bool idr = std::any_of(nals.begin(), nals.end(), [](Bytes nal) { return (nal.front() & 0x1f) == 5; });
        const bool frame = std::any_of(nals.begin(), nals.end(), [](Bytes nal) {
            const auto type = nal.front() & 0x1f;
            return type >= 1 && type <= 5;
        });
        if (!frame) return;
        if (idr && (!ready_.load() || sps_.empty() || pps_.empty())) {
            if (!ReadEncoderDescription()) {
                End(EndReason::EncoderError);
                return;
            }
            if (!sps_.empty() && !pps_.empty() && Granted()) ready_.store(true);
        }
        const auto host = host_.load();
        if (!host || !Active() || (!idr && sentContinuity_ != packet.continuity) || sps_.empty() || pps_.empty()) return;
        if (!ah_host_wait_window(host, 0)) {
            LoseContinuity();
            return;
        }
        std::vector<uint8_t> annexB;
        annexB.reserve(packet.bytes.size() + nals.size() + 4);
        for (const auto nal : nals) {
            const uint8_t type = nal.front() & 0x1f;
            if (type != 7 && type != 8) AppendNal(annexB, nal);
        }
        // Surface timestamps arrive from the encoder as presentation microseconds.
        const int64_t pts = packet.pts;
        if (idr) {
            std::vector<uint8_t> parameterSets(sps_);
            parameterSets.insert(parameterSets.end(), pps_.begin(), pps_.end());
            if (!Active() || packet.continuity != continuity_.load()) return;
            ah_host_video(host, parameterSets.data(), parameterSets.size(), kParameterSets, pts, kH264, width_, height_);
        }
        if (!Active() || packet.continuity != continuity_.load()) return;
        ah_host_video(host, annexB.data(), annexB.size(), idr ? kKeyFrame : 0, pts, kH264, width_, height_);
        sentContinuity_ = packet.continuity;
        if (idr) keyRequested_ = false;
    }

    void ApplyHostFeedback()
    {
        const auto host = host_.load();
        if (host && Active()) {
            const std::unique_ptr<char, decltype(&ah_string_free)> tick(ah_host_tick(host), ah_string_free);
            if (tick) {
                const std::string_view json(tick.get());
                if (json.find(R"("key":true)") != std::string_view::npos) keyRequested_ = true;
                constexpr std::string_view kbpsKey = R"("kbps":)";
                const auto offset = json.find(kbpsKey);
                int64_t kbps = 0;
                if (offset != std::string_view::npos &&
                    std::from_chars(json.data() + offset + kbpsKey.size(), json.data() + json.size(), kbps).ec == std::errc{} &&
                    kbps > 0 && kbps <= INT32_MAX) {
                    const auto bitrate = std::clamp<int64_t>(kbps * 1000, bitrateRange_.minVal, bitrateRange_.maxVal);
                    const Format format(OH_AVFormat_Create(), OH_AVFormat_Destroy);
                    if (format && Granted() && OH_AVFormat_SetLongValue(format.get(), OH_MD_KEY_BITRATE, bitrate)) {
                        Check("Update encoder bitrate", OH_VideoEncoder_SetParameter(encoder_, format.get()));
                    }
                }
            }
        }
        const auto now = Clock::now();
        const bool needsKey = !ready_.load() || (host && (keyRequested_ || sentContinuity_ != continuity_.load()));
        if (!needsKey || now < nextKeyRequest_ || !Granted()) return;
        nextKeyRequest_ = now + 250ms;
        const Format format(OH_AVFormat_Create(), OH_AVFormat_Destroy);
        if (format && OH_AVFormat_SetIntValue(format.get(), OH_MD_KEY_REQUEST_I_FRAME, 1)) {
            Check("Request encoder keyframe", OH_VideoEncoder_SetParameter(encoder_, format.get()));
        }
    }

    void Run()
    {
        try {
            while (end_.load() == EndReason::Running) {
                CheckDisplay();
                if (Granted() && !frameRateSet_) {
                    frameRateSet_ = true;
                    Check("Limit screen capture frame rate", OH_AVScreenCapture_SetMaxVideoFrameRate(capture_, kFps));
                }
                ApplyHostFeedback();
                EncodedPacket packet;
                {
                    std::unique_lock lock(queueMutex_);
                    if (queue_.empty()) wake_.wait_for(lock, 20ms);
                    if (queue_.empty()) continue;
                    packet = std::move(queue_.front());
                    queue_.pop_front();
                }
                if (end_.load() == EndReason::Running) Forward(packet);
            }
        } catch (...) {
            End(EndReason::EncoderError);
        }
        CloseMedia();
    }

    CaptureExtensions extensions_;
    DisplayGeometry display_;
    int32_t width_ = 0;
    int32_t height_ = 0;
    OH_AVRange bitrateRange_{};
    OH_AVScreenCapture* capture_ = nullptr;
    OH_AVCodec* encoder_ = nullptr;
    OHNativeWindow* window_ = nullptr;
    uint32_t displayListener_ = 0;
    uint32_t foldListener_ = 0;
    bool watchingDisplay_ = false;
    bool watchingFold_ = false;
    bool captureRequested_ = false;
    bool encoderStarted_ = false;
    bool frameRateSet_ = false;

    std::atomic<EndReason> end_{EndReason::Running};
    std::atomic<uint32_t> grant_{0};
    std::atomic<uint32_t> outputUsers_{kOutputClosed};
    std::atomic<uint64_t> displayVersion_{1};
    std::atomic<uint64_t> checkedDisplayVersion_{0};
    std::atomic<uint64_t> continuity_{1};
    std::atomic<int64_t> host_{0};
    std::atomic<bool> ready_{false};
    bool reportedEnd_ = false;
    bool reportedStart_ = false;

    std::thread thread_;
    std::condition_variable wake_;
    std::mutex queueMutex_;
    std::deque<EncodedPacket> queue_;
    size_t lengthSize_ = 0;
    std::vector<uint8_t> sps_;
    std::vector<uint8_t> pps_;
    uint64_t sentContinuity_ = 0;
    bool keyRequested_ = false;
    Clock::time_point nextKeyRequest_{};
    Clock::time_point nextDisplayCheck_{};
};

std::shared_ptr<HostCapture> FindCapture(void* token)
{
    std::lock_guard lock(captureSlotMutex);
    if (captureSlot && (!token || static_cast<uintptr_t>(captureSlot->id) == reinterpret_cast<uintptr_t>(token))) {
        return captureSlot;
    }
    return {};
}

struct CaptureOwner {
    std::shared_ptr<HostCapture> capture;

    void Stop()
    {
        if (!capture) return;
        capture->Stop();
        std::lock_guard lock(captureSlotMutex);
        captureSlot.reset();
        capture.reset();
    }
};

int64_t ReadId(napi_env env, napi_value value, int64_t max = kMaxHandle)
{
    double number = 0;
    if (!value || napi_get_value_double(env, value, &number) != napi_ok || !std::isfinite(number) ||
        number < 1 || number > static_cast<double>(max) || std::trunc(number) != number) return 0;
    return static_cast<int64_t>(number);
}

napi_value Throw(napi_env env, const char* message)
{
    napi_throw_error(env, nullptr, message);
    return nullptr;
}

napi_value Undefined(napi_env env)
{
    napi_value value = nullptr;
    napi_get_undefined(env, &value);
    return value;
}

struct Call {
    size_t argc = 2;
    napi_value args[2]{};
    CaptureOwner* owner = nullptr;

    bool Read(napi_env env, napi_callback_info info)
    {
        void* data = nullptr;
        if (napi_get_cb_info(env, info, &argc, args, nullptr, &data) != napi_ok || !data) return false;
        owner = static_cast<CaptureOwner*>(data);
        return true;
    }

    bool Matches(napi_env env) const
    {
        return argc > 0 && owner->capture && owner->capture->id == ReadId(env, args[0]);
    }
};

napi_value Start(napi_env env, napi_callback_info info)
{
    Call call;
    if (!call.Read(env, info) || call.argc != 2) return Throw(env, "Display width and height are required");
    const auto width = static_cast<int32_t>(ReadId(env, call.args[0], UINT16_MAX));
    const auto height = static_cast<int32_t>(ReadId(env, call.args[1], UINT16_MAX));
    if (width == 0 || height == 0) return Throw(env, "Invalid default display dimensions");
    try {
        {
            std::lock_guard lock(captureSlotMutex);
            if (captureSlot || nextCaptureId > kMaxHandle) return Throw(env, "A screen capture is already open");
            call.owner->capture = std::make_shared<HostCapture>(nextCaptureId++);
            captureSlot = call.owner->capture;
        }
        if (const char* error = call.owner->capture->Start(width, height)) {
            call.owner->Stop();
            return Throw(env, error);
        }
        napi_value value = nullptr;
        if (napi_create_int64(env, call.owner->capture->id, &value) == napi_ok) return value;
    } catch (...) {
        call.owner->Stop();
        return Throw(env, "Unable to initialize screen sharing");
    }
    call.owner->Stop();
    return Throw(env, "Unable to create a screen sharing handle");
}

napi_value Poll(napi_env env, napi_callback_info info)
{
    Call call;
    if (!call.Read(env, info) || !call.Matches(env)) return Undefined(env);
    try {
        const auto event = call.owner->capture->Poll();
        if (event.empty()) return Undefined(env);
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, event.data(), event.size(), &value) == napi_ok) return value;
    } catch (...) {
        return Throw(env, "Unable to allocate a screen sharing event");
    }
    return Throw(env, "Unable to create a screen sharing event");
}

napi_value Bind(napi_env env, napi_callback_info info)
{
    Call call;
    if (!call.Read(env, info) || call.argc != 2 || !call.Matches(env)) return Throw(env, "Invalid screen capture handle");
    const auto host = ReadId(env, call.args[1]);
    if (!host || !call.owner->capture->Bind(host)) return Throw(env, "Screen capture cannot be bound to this host");
    return Undefined(env);
}

napi_value Stop(napi_env env, napi_callback_info info)
{
    Call call;
    if (call.Read(env, info) && call.Matches(env)) call.owner->Stop();
    return Undefined(env);
}

void Cleanup(void* data)
{
    const std::unique_ptr<CaptureOwner> owner(static_cast<CaptureOwner*>(data));
    owner->Stop();
}
} // namespace

void RegisterHostCapture(napi_env env, napi_value exports)
{
    auto owner = std::unique_ptr<CaptureOwner>(new (std::nothrow) CaptureOwner());
    if (!owner || napi_add_env_cleanup_hook(env, Cleanup, owner.get()) != napi_ok) {
        Throw(env, "Unable to register screen sharing cleanup");
        return;
    }
    auto* data = owner.release();
    const napi_property_descriptor props[] = {
        {"hostCaptureStart", nullptr, Start, nullptr, nullptr, nullptr, napi_default, data},
        {"hostCapturePoll", nullptr, Poll, nullptr, nullptr, nullptr, napi_default, data},
        {"hostCaptureBind", nullptr, Bind, nullptr, nullptr, nullptr, napi_default, data},
        {"hostCaptureStop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, data},
    };
    if (napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props) != napi_ok) {
        Throw(env, "Unable to register screen sharing functions");
    }
}
