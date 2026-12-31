#include "riv_renderer.h"

#include <hilog/log.h>

#include <utility>
#include <vector>

namespace {
constexpr unsigned int kLogDomain = 0xD002;
constexpr char kLogTag[] = "AirhandRiv";
/// `ah_riv_decode` 的 `update`：见 crates/airhand-mobile/src/riv.rs 的 `Update`
constexpr int kUpdateSize = 12;
constexpr int kDesktopRight = 2;
constexpr int kDesktopBottom = 3;
constexpr int kVideoCodec = 8;

/// 屏幕坐标（y 向下）当纹理坐标的上边：解出来的 RGBA 第一行就是画面最上面那行
constexpr float kVertices[] = {
    -1.0f, -1.0f,
    -1.0f, 1.0f,
    1.0f, -1.0f,
    1.0f, 1.0f,
};

const char kVertexShader[] =
    "#version 300 es\n"
    "layout(location = 0) in vec2 a_pos;\n"
    "out vec2 v_uv;\n"
    "void main() {\n"
    "    v_uv = vec2(a_pos.x * 0.5 + 0.5, 0.5 - a_pos.y * 0.5);\n"
    "    gl_Position = vec4(a_pos, 0.0, 1.0);\n"
    "}\n";

const char kFragmentShader[] =
    "#version 300 es\n"
    "precision mediump float;\n"
    "in vec2 v_uv;\n"
    "uniform sampler2D u_screen;\n"
    "out vec4 o_color;\n"
    "void main() {\n"
    "    o_color = texture(u_screen, v_uv);\n"
    "}\n";

GLuint Compile(GLenum type, const char* source)
{
    const GLuint shader = glCreateShader(type);
    if (shader == 0) return 0;
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);
    GLint ok = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (ok != GL_TRUE) {
        char log[256] = {};
        glGetShaderInfoLog(shader, sizeof(log) - 1, nullptr, log);
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "shader: %{public}s", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}
} // namespace

RivRenderer::RivRenderer(uint64_t surfaceId)
    : surfaceId_(surfaceId), decoder_(ah_riv_new())
{
}

RivRenderer::~RivRenderer()
{
    Close();
    if (decoder_ != nullptr) ah_riv_free(std::exchange(decoder_, nullptr));
}

bool RivRenderer::Open()
{
    if (display_ != EGL_NO_DISPLAY) return true;
    OHNativeWindow* window = nullptr;
    if (OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId_, &window) != 0 || window == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "no native window for the surface");
        return false;
    }
    window_ = window;
    display_ = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display_ == EGL_NO_DISPLAY || eglInitialize(display_, nullptr, nullptr) != EGL_TRUE) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "eglInitialize failed");
        Close();
        return false;
    }
    const EGLint configAttributes[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE};
    EGLint configs = 0;
    if (eglChooseConfig(display_, configAttributes, &config_, 1, &configs) != EGL_TRUE || configs < 1) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "no EGL config");
        Close();
        return false;
    }
    const EGLint contextAttributes[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    context_ = eglCreateContext(display_, config_, EGL_NO_CONTEXT, contextAttributes);
    if (context_ == EGL_NO_CONTEXT) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "no EGL context");
        Close();
        return false;
    }
    surface_ = eglCreateWindowSurface(display_, config_, reinterpret_cast<EGLNativeWindowType>(window_), nullptr);
    if (surface_ == EGL_NO_SURFACE || eglMakeCurrent(display_, surface_, surface_, context_) != EGL_TRUE) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "no EGL window surface");
        Close();
        return false;
    }

    const GLuint vertex = Compile(GL_VERTEX_SHADER, kVertexShader);
    const GLuint fragment = Compile(GL_FRAGMENT_SHADER, kFragmentShader);
    if (vertex == 0 || fragment == 0) {
        if (vertex != 0) glDeleteShader(vertex);
        if (fragment != 0) glDeleteShader(fragment);
        Close();
        return false;
    }
    program_ = glCreateProgram();
    glAttachShader(program_, vertex);
    glAttachShader(program_, fragment);
    glLinkProgram(program_);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    GLint linked = GL_FALSE;
    glGetProgramiv(program_, GL_LINK_STATUS, &linked);
    if (linked != GL_TRUE) {
        char log[256] = {};
        glGetProgramInfoLog(program_, sizeof(log) - 1, nullptr, log);
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "link: %{public}s", log);
        Close();
        return false;
    }
    sampler_ = glGetUniformLocation(program_, "u_screen");
    glGenBuffers(1, &buffer_);
    glBindBuffer(GL_ARRAY_BUFFER, buffer_);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kVertices), kVertices, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 2 * sizeof(float), nullptr);
    glEnableVertexAttribArray(0);
    return true;
}

bool RivRenderer::Texture(uint16_t width, uint16_t height)
{
    if (texture_ != 0 && width == width_ && height == height_) return true;
    if (texture_ == 0) glGenTextures(1, &texture_);
    glBindTexture(GL_TEXTURE_2D, texture_);
    // 画面和窗口是 1:1 的：放大时也不要插值，否则文字会糊
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    // 先铺一屏黑：RIV 刷新会给整屏脏矩形，但万一不是，也不能把没写过的显存画出来
    const std::vector<uint8_t> blank(static_cast<size_t>(width) * height * 4, 0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, blank.data());
    if (glGetError() != GL_NO_ERROR) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "texture allocation failed");
        return false;
    }
    width_ = width;
    height_ = height;
    return true;
}

bool RivRenderer::Draw()
{
    EGLint width = 0;
    EGLint height = 0;
    if (eglQuerySurface(display_, surface_, EGL_WIDTH, &width) != EGL_TRUE ||
        eglQuerySurface(display_, surface_, EGL_HEIGHT, &height) != EGL_TRUE || width <= 0 || height <= 0) {
        return false;
    }
    glViewport(0, 0, width, height);
    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(program_);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, texture_);
    if (sampler_ >= 0) glUniform1i(sampler_, 0);
    glBindBuffer(GL_ARRAY_BUFFER, buffer_);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 2 * sizeof(float), nullptr);
    glEnableVertexAttribArray(0);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    const GLenum error = glGetError();
    if (error != GL_NO_ERROR) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "draw error 0x%{public}x", error);
        return false;
    }
    return eglSwapBuffers(display_, surface_) == EGL_TRUE;
}

bool RivRenderer::Submit(const uint8_t* packet, size_t size, bool key, uint16_t width, uint16_t height)
{
    if (decoder_ == nullptr || packet == nullptr || width == 0 || height == 0) return false;
    if (!Open()) return false;
    int32_t update[kUpdateSize] = {};
    update[kVideoCodec] = -1;
    const uint8_t* pixels = nullptr;
    if (!ah_riv_decode(decoder_, packet, size, key, width, height, mask_, update, &pixels)) {
        return false;
    }
    // 声明了只看无损桌面（mask = 0），对方却发了视频层：这台设备没法合成它
    if (update[kVideoCodec] >= 0) {
        OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag, "unexpected RIV video layer");
        return false;
    }
    if (!Texture(width, height)) return false;
    const int32_t dirtyWidth = update[kDesktopRight];
    const int32_t dirtyHeight = update[kDesktopBottom];
    const bool dirty = dirtyWidth > 0 && dirtyHeight > 0;
    const bool valid = update[0] >= 0 && update[1] >= 0 && update[0] + dirtyWidth <= width &&
        update[1] + dirtyHeight <= height;
    if (dirty && valid && pixels != nullptr) {
        glBindTexture(GL_TEXTURE_2D, texture_);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glTexSubImage2D(GL_TEXTURE_2D, 0, update[0], update[1], dirtyWidth, dirtyHeight,
            GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        if (glGetError() != GL_NO_ERROR) {
            OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag, "desktop upload failed");
            return false;
        }
    }
    return Draw();
}

void RivRenderer::Close()
{
    if (display_ != EGL_NO_DISPLAY) {
        eglMakeCurrent(display_, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (texture_ != 0) {
            glDeleteTextures(1, &texture_);
            texture_ = 0;
        }
        if (buffer_ != 0) {
            glDeleteBuffers(1, &buffer_);
            buffer_ = 0;
        }
        if (program_ != 0) {
            glDeleteProgram(program_);
            program_ = 0;
        }
        if (surface_ != EGL_NO_SURFACE) {
            eglDestroySurface(display_, surface_);
            surface_ = EGL_NO_SURFACE;
        }
        if (context_ != EGL_NO_CONTEXT) {
            eglDestroyContext(display_, context_);
            context_ = EGL_NO_CONTEXT;
        }
        eglTerminate(display_);
        display_ = EGL_NO_DISPLAY;
    }
    sampler_ = -1;
    width_ = 0;
    height_ = 0;
    if (window_ != nullptr) {
        OH_NativeWindow_DestroyNativeWindow(window_);
        window_ = nullptr;
    }
}
