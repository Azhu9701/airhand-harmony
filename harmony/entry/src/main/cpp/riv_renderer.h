// RIV（无损桌面 + 可选视频层）的接收端：把桌面脏矩形画进一张 RGBA 纹理，再画到 XComponent
// 的 Surface 上。没有视频层时（`rivVideoMask = 0`）只有桌面这一层，不需要视频解码器。
//
// 逐包的语义见 crates/airhand-mobile/src/riv.rs 的 `Update`：解出来的 `pixels` 只是脏矩形那
// 一块的 RGBA（紧排，行距 = 宽 * 4），所以每帧只上传变化的部分，整屏不重画。
//
// 只有 RIV 的媒体线程（`napi_init.cpp` 的 `RunMedia`）用它，解码和画都在同一个线程上。
#ifndef AIRHAND_RIV_RENDERER_H
#define AIRHAND_RIV_RENDERER_H

#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <native_window/external_window.h>

#include <cstddef>
#include <cstdint>

#include "airhand.h"

class RivRenderer {
public:
    explicit RivRenderer(uint64_t surfaceId);
    ~RivRenderer();
    RivRenderer(const RivRenderer&) = delete;
    RivRenderer& operator=(const RivRenderer&) = delete;

    /// 解一个 RIV 包并呈现。返回 false 表示这一帧没画成：调用方去要一次关键帧（RIV 刷新），
    /// 连续失败就说明这台设备的 GL 路径走不通，该退回 H.264。
    bool Submit(const uint8_t* packet, size_t size, bool key, uint16_t width, uint16_t height);

private:
    bool Open();
    bool Texture(uint16_t width, uint16_t height);
    bool Draw();
    void Close();

    uint64_t surfaceId_ = 0;
    AhRiv* decoder_ = nullptr;
    /// 本机没有视频解码器参与 RIV 的视频层：空集表示只要无损桌面（见 `QualitySettings::riv_video_mask`）
    uint8_t mask_ = 0;

    OHNativeWindow* window_ = nullptr;
    EGLDisplay display_ = EGL_NO_DISPLAY;
    EGLContext context_ = EGL_NO_CONTEXT;
    EGLSurface surface_ = EGL_NO_SURFACE;
    EGLConfig config_ = nullptr;
    GLuint program_ = 0;
    GLuint buffer_ = 0;
    GLuint texture_ = 0;
    GLint sampler_ = -1;
    uint16_t width_ = 0;
    uint16_t height_ = 0;
};

#endif
