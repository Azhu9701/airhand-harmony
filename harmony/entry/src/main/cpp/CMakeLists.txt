cmake_minimum_required(VERSION 3.16)
project(airhand_harmony LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

get_filename_component(AIRHAND_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
# DevEco may use BiSheng for C++, while Cargo needs the OpenHarmony clang wrapper with its sysroot.
if(EXISTS "${OHOS_SDK_NATIVE}/llvm/bin/aarch64-unknown-linux-ohos-clang")
    set(LLVM_BIN "${OHOS_SDK_NATIVE}/llvm/bin")
else()
    get_filename_component(LLVM_BIN "${CMAKE_C_COMPILER}" DIRECTORY)
endif()
set(RUST_TARGET aarch64-unknown-linux-ohos)
set(RUST_OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/rust")
set(AIRHAND_CORE "${RUST_OUTPUT}/${RUST_TARGET}/release/libairhand_ios.a")
find_program(CARGO_EXECUTABLE cargo HINTS "$ENV{HOME}/.cargo/bin" REQUIRED)

# The mobile C ABI is shared with the iOS client. Cargo tracks the Rust sources.
add_custom_target(airhand_core
    COMMAND ${CMAKE_COMMAND} -E env
        "CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=${LLVM_BIN}/aarch64-unknown-linux-ohos-clang"
        "CC_aarch64_unknown_linux_ohos=${LLVM_BIN}/aarch64-unknown-linux-ohos-clang"
        "AR_aarch64_unknown_linux_ohos=${LLVM_BIN}/llvm-ar"
        "CARGO_TARGET_DIR=${RUST_OUTPUT}"
        "${CARGO_EXECUTABLE}" build --locked --release --target ${RUST_TARGET}
    WORKING_DIRECTORY "${AIRHAND_ROOT}/ios/native"
    BYPRODUCTS "${AIRHAND_CORE}"
    VERBATIM)

include(FetchContent)
# Advanced SIMD is part of the arm64-v8a ABI. No runtime feature probe is needed.
set(OPUS_MAY_HAVE_NEON OFF CACHE BOOL "Probe for optional NEON at runtime" FORCE)
set(OPUS_PRESUME_NEON ON CACHE BOOL "Use the ARM64 NEON baseline" FORCE)
FetchContent_Declare(opus
    URL https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
    URL_HASH SHA256=6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1)
FetchContent_MakeAvailable(opus)
set_target_properties(opus PROPERTIES POSITION_INDEPENDENT_CODE ON)

add_library(airhand SHARED
    napi_init.cpp
    video_decoder.cpp
    audio_renderer.cpp
    riv_renderer.cpp
    host_bridge.cpp
    host_capture.cpp)
add_dependencies(airhand airhand_core)
target_include_directories(airhand PRIVATE "${AIRHAND_ROOT}/ios/native/include")
target_link_options(airhand PRIVATE -Wl,--no-undefined)
target_link_libraries(airhand PRIVATE
    "${AIRHAND_CORE}"
    libace_napi.z.so
    libnative_media_vdec.so
    libnative_media_venc.so
    libnative_avscreen_capture.so
    libnative_display_manager.so
    Opus::opus
    libohaudio.so
    libnative_media_codecbase.so
    libnative_media_core.so
    libnative_window.so
    EGL
    GLESv3
    libhilog_ndk.z.so)
