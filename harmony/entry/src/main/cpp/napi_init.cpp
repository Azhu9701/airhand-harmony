#include <napi/native_api.h>
#include <hilog/log.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>

#include "airhand.h"
#include "audio_renderer.h"
#include "host_bridge.h"
#include "host_capture.h"
#include "riv_renderer.h"
#include "video_decoder.h"

namespace {
constexpr size_t EVENT_LIMIT = 64;
constexpr size_t INPUT_LIMIT = 64;
constexpr char CLOSED[] = R"({"err":{"kind":"notConnected"}})";

std::string Take(char* value) {
    std::unique_ptr<char, decltype(&ah_string_free)> owned(value, ah_string_free);
    return value ? std::string(value) : std::string();
}

// 画面包头（见 airhand-proto 的 media 模块）：定长 24 字节，之后是一串 `类型 u8 | 长度 u8 | 值`。
// 头长度在第 3 个字节里，负载从那里开始；本版本认识的扩展只有"归属代次"（类型 2，u32 LE）。
constexpr size_t MEDIA_HEADER_LEN = 24;
constexpr uint8_t MEDIA_EXT_GENERATION = 2;
/// `airhand_proto::session::Codec::Riv`（编号 4）：外层是无损桌面，视频层按掩码协商
constexpr uint8_t CODEC_RIV = 4;
/// 连续这么多帧画不出来就退回 H.264
constexpr int RIV_FAILURE_LIMIT = 3;

/// 从画面包头里取归属代次。头长不合规、或者扩展被截断时返回 false（这个包要丢掉）。
bool PacketGeneration(const uint8_t* packet, size_t size, uint32_t* generation) {
    if (size < MEDIA_HEADER_LEN) return false;
    const size_t header = packet[3];
    if (header < MEDIA_HEADER_LEN || header > size) return false;
    *generation = 0;
    size_t offset = MEDIA_HEADER_LEN;
    while (offset + 2 <= header) {
        const uint8_t type = packet[offset];
        const size_t length = packet[offset + 1];
        const size_t value = offset + 2;
        if (value + length > header) return false;
        if (type == MEDIA_EXT_GENERATION && length == 4) {
            *generation = static_cast<uint32_t>(packet[value]) |
                (static_cast<uint32_t>(packet[value + 1]) << 8) |
                (static_cast<uint32_t>(packet[value + 2]) << 16) |
                (static_cast<uint32_t>(packet[value + 3]) << 24);
        }
        offset = value + length;
    }
    return true;
}

class Controller {
public:
    explicit Controller(int64_t handle) : handle_(handle), inputThread_([this] { RunInput(); }) {}
    ~Controller() {
        Detach();
        {
            std::lock_guard lock(inputMutex_);
            stoppingInput_ = true;
            input_.clear();
        }
        inputWake_.notify_one();
        inputThread_.join();
        ah_ctl_stop(handle_);
    }

    std::string Call(const std::string& json) const { return Take(ah_ctl_call(handle_, json.c_str())); }
    std::string Poll() const { return Take(ah_ctl_poll_event(handle_, 0)); }
    void SetAudio(bool enabled) {
        if (audioEnabled_.exchange(enabled) && !enabled) resetAudio_ = true;
    }

    bool Attach(uint32_t sid, uint64_t surfaceId, uint32_t generation) {
        if (sid_ == sid && surface_ == surfaceId && mediaThread_.joinable()) return true;
        Detach();
        sid_ = sid;
        surface_ = surfaceId;
        stoppingMedia_ = false;
        mediaThread_ = std::thread([this, sid, surfaceId, generation] { RunMedia(sid, surfaceId, generation); });
        return true;
    }

    void Detach() {
        if (mediaThread_.joinable()) {
            stoppingMedia_ = true;
            mediaThread_.join();
        }
        std::lock_guard lock(eventMutex_);
        sessionEvents_.clear();
    }

    std::string PollSession() {
        std::lock_guard lock(eventMutex_);
        if (sessionEvents_.empty()) return {};
        auto event = std::move(sessionEvents_.front());
        sessionEvents_.pop_front();
        return event;
    }

    void EnqueueInput(std::string json) {
        if (!sid_ || json.empty()) return;
        {
            std::lock_guard lock(inputMutex_);
            if (input_.size() == INPUT_LIMIT) {
                input_.clear();
                input_.push_back(InputCommand(sid_, R"([{"type":"releaseAll"}])"));
                inputWake_.notify_one();
                return;
            }
            input_.push_back(std::move(json));
        }
        inputWake_.notify_one();
    }

private:
    static std::string InputCommand(uint32_t sid, const char* events) {
        return "{\"cmd\":\"input\",\"sid\":" + std::to_string(sid) + ",\"events\":" + events + "}";
    }

    void RunInput() {
        while (true) {
            std::string json;
            {
                std::unique_lock lock(inputMutex_);
                inputWake_.wait(lock, [this] { return stoppingInput_ || !input_.empty(); });
                if (stoppingInput_) return;
                json = std::move(input_.front());
                input_.pop_front();
            }
            Call(json);
        }
    }

    void PushEvent(std::string event) {
        std::lock_guard lock(eventMutex_);
        if (sessionEvents_.size() == EVENT_LIMIT) sessionEvents_.pop_front();
        sessionEvents_.push_back(std::move(event));
    }

    void RunMedia(uint32_t sid, uint64_t surfaceId, uint32_t generation) {
        using Clock = std::chrono::steady_clock;
        VideoDecoder decoder(surfaceId);
        std::unique_ptr<RivRenderer> riv;
        int rivFailures = 0;
        bool rivDisabled = false;
        std::unique_ptr<AudioRenderer> audio;
        const auto keyframe = "{\"cmd\":\"keyframe\",\"sid\":" + std::to_string(sid) + "}";
        auto lastRequest = Clock::now();
        Call(keyframe);
        while (!stoppingMedia_) {
            const bool reset = resetAudio_.exchange(false);
            if (audio && (reset || !audioEnabled_)) audio.reset();
            uint8_t* data = nullptr;
            size_t size = 0;
            const int result = ah_ctl_poll_session(handle_, sid, 20, &data, &size);
            if (result < 0) {
                if (!stoppingMedia_) PushEvent(R"({"type":"closed"})");
                return;
            }
            if (result == 0 || !data) continue;
            if (size && data[0] == '{') {
                PushEvent(std::string(reinterpret_cast<const char*>(data), size));
            } else if (size >= 24 && data[0] == 3 && audioEnabled_) {
                if (!audio) {
                    OH_LOG_Print(LOG_APP, LOG_INFO, 0xD002, "AirhandAudio", "Received remote audio packet");
                    audio = std::make_unique<AudioRenderer>();
                }
                audio->submit(data, size);
            } else if (size >= MEDIA_HEADER_LEN && data[0] == 1 && data[12] == 0) {
                uint32_t packetGeneration = 0;
                const uint32_t seq = static_cast<uint32_t>(data[4]) |
                    (static_cast<uint32_t>(data[5]) << 8) |
                    (static_cast<uint32_t>(data[6]) << 16) |
                    (static_cast<uint32_t>(data[7]) << 24);
                if (!PacketGeneration(data, size, &packetGeneration)) {
                    // 头都不合规：丢掉，别让解码器去猜。
                } else if (packetGeneration != generation) {
                    // 换源之前那一代的帧：既不解也不确认，等新代次的关键帧。
                } else if (data[2] == CODEC_RIV) {
                    // RIV：无损桌面（只在有变化的地方重画），视频层按掩码协商，本机不参与
                    const size_t header = data[3];
                    const uint16_t width = static_cast<uint16_t>(data[8] | (data[9] << 8));
                    const uint16_t height = static_cast<uint16_t>(data[10] | (data[11] << 8));
                    if (!rivDisabled && !riv) riv = std::make_unique<RivRenderer>(surfaceId);
                    const bool drawn = !rivDisabled && riv &&
                        riv->Submit(data + header, size - header, (data[1] & 1) != 0, width, height);
                    if (drawn) {
                        rivFailures = 0;
                        ah_ctl_ack(handle_, sid, seq);
                    } else if (!rivDisabled) {
                        // 这条路径画不出来（GL 上下文、纹理或包本身）：要刷新，连着几次就退回 H.264
                        if (Clock::now() - lastRequest >= std::chrono::milliseconds(350)) {
                            Call(keyframe);
                            lastRequest = Clock::now();
                        }
                        if (++rivFailures >= RIV_FAILURE_LIMIT) {
                            OH_LOG_Print(LOG_APP, LOG_WARN, 0xD002, "AirhandVideo",
                                "RIV unavailable, falling back to H.264");
                            rivDisabled = true;
                            riv.reset();
                            PushEvent(R"({"type":"rivFailed"})");
                        }
                    }
                } else if (decoder.submit(data, size)) {
                    ah_ctl_ack(handle_, sid, seq);
                } else if (Clock::now() - lastRequest >= std::chrono::milliseconds(350)) {
                    Call(keyframe);
                    lastRequest = Clock::now();
                }
            }
            ah_bytes_free(data, size);
        }
    }

    int64_t handle_;
    uint32_t sid_ = 0;
    uint64_t surface_ = 0;
    std::mutex eventMutex_;
    std::deque<std::string> sessionEvents_;
    std::atomic<bool> stoppingMedia_{false};
    std::atomic<bool> audioEnabled_{false};
    std::atomic<bool> resetAudio_{false};
    std::thread mediaThread_;
    std::mutex inputMutex_;
    std::condition_variable inputWake_;
    std::deque<std::string> input_;
    bool stoppingInput_ = false;
    std::thread inputThread_;
};

std::unordered_map<int64_t, std::shared_ptr<Controller>> controllers;

napi_value Value(napi_env env, const std::string& value) {
    napi_value result;
    if (value.empty()) napi_get_undefined(env, &result);
    else napi_create_string_utf8(env, value.data(), value.size(), &result);
    return result;
}

std::string Text(napi_env env, napi_value val) {
    if (!val) return {};
    size_t size = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &size) != napi_ok) return {};
    std::string text(size + 1, '\0');
    napi_get_value_string_utf8(env, val, text.data(), text.size(), &size);
    text.resize(size);
    return text;
}

int64_t Handle(napi_env env, napi_value val) {
    int64_t num = 0;
    if (val) napi_get_value_int64(env, val, &num);
    return num;
}

std::shared_ptr<Controller> Lookup(napi_env env, napi_value val) {
    const auto it = controllers.find(Handle(env, val));
    return it == controllers.end() ? nullptr : it->second;
}

napi_value Start(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    char* err = nullptr;
    const auto handle = ah_ctl_start(Text(env, argv[0]).c_str(), &err);
    if (!handle) {
        const auto error = Take(err);
        napi_throw_error(env, nullptr, error.c_str());
        return nullptr;
    }
    controllers.emplace(handle, std::make_shared<Controller>(handle));
    napi_value result;
    napi_create_int64(env, handle, &result);
    return result;
}

napi_value Stop(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    const auto it = controllers.find(Handle(env, argv[0]));
    if (it != controllers.end()) {
        it->second->Detach();
        controllers.erase(it);
    }
    return Value(env, {});
}

struct CallWork {
    std::shared_ptr<Controller> ctl;
    std::string json;
    std::string result;
    napi_async_work work;
    napi_deferred promise;
};

napi_value Call(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    auto job = std::make_unique<CallWork>();
    job->ctl = Lookup(env, argv[0]);
    job->json = Text(env, argv[1]);
    napi_value promise;
    napi_create_promise(env, &job->promise, &promise);
    const auto name = Value(env, "Airhand command");
    const auto status = napi_create_async_work(env, nullptr, name,
        [](napi_env, void* data) {
            auto& job = *static_cast<CallWork*>(data);
            job.result = job.ctl ? job.ctl->Call(job.json) : CLOSED;
        },
        [](napi_env env, napi_status status, void* data) {
            std::unique_ptr<CallWork> job(static_cast<CallWork*>(data));
            napi_resolve_deferred(env, job->promise, Value(env, status == napi_ok ? job->result : CLOSED));
            napi_delete_async_work(env, job->work);
        }, job.get(), &job->work);
    if (status == napi_ok && napi_queue_async_work(env, job->work) == napi_ok) {
        job.release();
    } else {
        if (status == napi_ok) napi_delete_async_work(env, job->work);
        napi_resolve_deferred(env, job->promise, Value(env, CLOSED));
    }
    return promise;
}

napi_value Poll(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    void* session = nullptr;
    napi_get_cb_info(env, info, &argc, argv, nullptr, &session);
    auto ctl = Lookup(env, argv[0]);
    return Value(env, ctl ? (session ? ctl->PollSession() : ctl->Poll()) : std::string());
}

napi_value Attach(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    auto ctl = Lookup(env, argv[0]);
    uint32_t sid = 0;
    if (argv[1]) napi_get_value_uint32(env, argv[1], &sid);
    const auto surface = Text(env, argv[2]);
    const auto surfaceId = std::strtoull(surface.c_str(), nullptr, 10);
    uint32_t generation = 0;
    if (argv[3]) napi_get_value_uint32(env, argv[3], &generation);
    napi_value result;
    napi_get_boolean(env, ctl && sid && surfaceId && ctl->Attach(sid, surfaceId, generation), &result);
    return result;
}

napi_value Detach(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (auto ctl = Lookup(env, argv[0])) ctl->Detach();
    return Value(env, {});
}

napi_value Input(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (auto ctl = Lookup(env, argv[0])) ctl->EnqueueInput(Text(env, argv[1]));
    return Value(env, {});
}

napi_value SetAudio(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2]{};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    bool enabled = false;
    if (argv[1]) napi_get_value_bool(env, argv[1], &enabled);
    if (auto ctl = Lookup(env, argv[0])) ctl->SetAudio(enabled);
    return Value(env, {});
}

napi_value Init(napi_env env, napi_value exports) {
    static int session;
    const napi_property_descriptor props[] = {
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"call", nullptr, Call, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pollEvent", nullptr, Poll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"attach", nullptr, Attach, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"detach", nullptr, Detach, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pollSessionEvent", nullptr, Poll, nullptr, nullptr, nullptr, napi_default, &session},
        {"sendInput", nullptr, Input, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAudio", nullptr, SetAudio, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
    if (RegisterHostBridge(env, exports) != napi_ok) {
        napi_throw_error(env, nullptr, "Unable to register host bridge");
        return nullptr;
    }
    RegisterHostCapture(env, exports);
    return exports;
}

napi_module module = {1, 0, nullptr, Init, "airhand", nullptr, {nullptr}};
}

extern "C" __attribute__((constructor)) void RegisterAirhand() { napi_module_register(&module); }
