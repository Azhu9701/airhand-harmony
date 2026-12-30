#include "host_bridge.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <unordered_set>

#include "airhand.h"

namespace {
using RustString = std::unique_ptr<char, decltype(&ah_string_free)>;
using HostHandles = std::unordered_set<int64_t>;
constexpr int64_t MAX_SAFE_HANDLE = 9007199254740991;

napi_value Undefined(napi_env env) {
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

int64_t ReadHandle(napi_env env, napi_value value) {
    double number = 0;
    if (!value || napi_get_value_double(env, value, &number) != napi_ok ||
        !(number >= 1 && number <= MAX_SAFE_HANDLE) || std::trunc(number) != number) {
        return 0;
    }
    return static_cast<int64_t>(number);
}

std::unique_ptr<char[]> ReadJson(napi_env env, napi_value value) {
    size_t length = 0;
    if (!value || napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        napi_throw_type_error(env, nullptr, "Expected a host JSON string");
        return nullptr;
    }
    auto text = std::unique_ptr<char[]>(new (std::nothrow) char[length + 1]);
    if (!text) {
        napi_throw_error(env, nullptr, "Unable to allocate host JSON");
        return nullptr;
    }
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, text.get(), length + 1, &copied) != napi_ok ||
        copied != length || std::memchr(text.get(), '\0', copied)) {
        napi_throw_type_error(env, nullptr, "Expected a host JSON string without NUL bytes");
        return nullptr;
    }
    return text;
}

napi_value HostStart(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    void* data = nullptr;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, &data) != napi_ok) return nullptr;
    const auto config = ReadJson(env, argv[0]);
    if (!config) return nullptr;

    static std::once_flag initialized;
    std::call_once(initialized, [] { ah_init(nullptr, nullptr); });

    char* rawError = nullptr;
    const auto handle = ah_host_start(config.get(), &rawError);
    const RustString error(rawError, ah_string_free);
    if (!handle) {
        napi_throw_error(env, nullptr, error ? error.get() : "Unable to start host");
        return nullptr;
    }

    napi_value result = nullptr;
    if (handle < 1 || handle > MAX_SAFE_HANDLE || napi_create_int64(env, handle, &result) != napi_ok) {
        ah_host_stop(handle);
        napi_throw_error(env, nullptr, "Unable to return host handle");
        return nullptr;
    }
    try {
        static_cast<HostHandles*>(data)->insert(handle);
    } catch (const std::bad_alloc&) {
        ah_host_stop(handle);
        napi_throw_error(env, nullptr, "Unable to track host handle");
        return nullptr;
    }
    return result;
}

napi_value HostPoll(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    void* data = nullptr;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, &data) != napi_ok) return nullptr;
    const auto handle = ReadHandle(env, argv[0]);
    if (!static_cast<HostHandles*>(data)->contains(handle)) return Undefined(env);

    const RustString event(ah_host_poll_event(handle, 0), ah_string_free);
    if (!event) return Undefined(env);
    napi_value result = nullptr;
    if (napi_create_string_utf8(env, event.get(), std::strlen(event.get()), &result) != napi_ok) {
        napi_throw_error(env, nullptr, "Unable to return host event");
        return nullptr;
    }
    return result;
}

napi_value HostCall(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2]{};
    void* data = nullptr;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, &data) != napi_ok) return nullptr;
    const auto handle = ReadHandle(env, argv[0]);
    if (!static_cast<HostHandles*>(data)->contains(handle)) {
        napi_throw_error(env, nullptr, "Invalid or stopped host handle");
        return nullptr;
    }
    const auto command = ReadJson(env, argv[1]);
    if (!command) return nullptr;

    const RustString error(ah_host_call(handle, command.get()), ah_string_free);
    if (error) {
        napi_throw_error(env, nullptr, error.get());
        return nullptr;
    }
    return Undefined(env);
}

napi_value HostStop(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1]{};
    void* data = nullptr;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, &data) != napi_ok) return nullptr;
    const auto handle = ReadHandle(env, argv[0]);
    if (static_cast<HostHandles*>(data)->erase(handle)) ah_host_stop(handle);
    return Undefined(env);
}

void CleanupHosts(void* data) {
    const std::unique_ptr<HostHandles> handles(static_cast<HostHandles*>(data));
    for (const auto handle : *handles) ah_host_stop(handle);
}
}

napi_status RegisterHostBridge(napi_env env, napi_value exports) {
    auto handles = std::unique_ptr<HostHandles>(new (std::nothrow) HostHandles());
    if (!handles) return napi_generic_failure;
    const auto status = napi_add_env_cleanup_hook(env, CleanupHosts, handles.get());
    if (status != napi_ok) return status;

    // These callbacks share the handles of this ArkTS environment.
    auto* data = handles.release();
    const napi_property_descriptor props[] = {
        {"hostStart", nullptr, HostStart, nullptr, nullptr, nullptr, napi_default, data},
        {"hostPoll", nullptr, HostPoll, nullptr, nullptr, nullptr, napi_default, data},
        {"hostCall", nullptr, HostCall, nullptr, nullptr, nullptr, napi_default, data},
        {"hostStop", nullptr, HostStop, nullptr, nullptr, nullptr, napi_default, data},
    };
    return napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
}
