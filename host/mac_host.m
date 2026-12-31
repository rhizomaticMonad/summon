#if !__has_feature(objc_arc)
#error "mac_host.m requires -fobjc-arc"
#endif

#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CATransaction.h>

#include "sm_host.h"

#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static const CGFloat kCanvasW = 588.0;
static const CGFloat kCanvasH = 120.0;
static const CGFloat kPillH   = 38.0;
static const CGFloat kOrbW    = 38.0;
static const CGFloat kRestCY  = 27.0;

static NSString *const kLaunchAgentLabel = @"com.rhizomaticmonad.summon";
static NSString *const kModelArchiveURL  = @"https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-streaming-fast-conformer-transducer-en-80ms-int8.tar.bz2";
static NSString *const kModelArchiveSHA256 = @"7bd33a914e93370a1ba9c2066d9e841bdcad8613fa2a00537c1ae15d851a14d8";
static const long long kLogRotateBytes = 1024 * 1024;

// -----------------------------------------------------------------------------
// Dynamic paths ($HOME/.local/share/summon)
// -----------------------------------------------------------------------------
static NSString *sm_data_dir_ns(void) {
    static NSString *dir = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *home = NSHomeDirectory();
        dir = [home stringByAppendingPathComponent:@".local/share/summon"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    });
    return dir;
}

static NSString *sm_model_dir_ns(void) {
    return [sm_data_dir_ns() stringByAppendingPathComponent:@"model"];
}

static NSString *sm_log_path_ns(void) {
    return [sm_data_dir_ns() stringByAppendingPathComponent:@"summon.log"];
}

static NSString *sm_launch_agent_path_ns(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/com.rhizomaticmonad.summon.plist"];
}

int32_t sm_host_data_dir(uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
    NSData *utf8 = [sm_data_dir_ns() dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = utf8.length;
    if (n > cap) n = cap;
    if (n > 0) memcpy(out, utf8.bytes, n);
    return (int32_t)n;
}

static uint64_t sm_uptime_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

uint64_t sm_host_now_ms(void) {
    return sm_uptime_ms();
}

uint64_t sm_host_unix_sec(void) {
    return (uint64_t)time(NULL);
}

static pthread_mutex_t g_log_mu = PTHREAD_MUTEX_INITIALIZER;

static size_t sm_utf8_safe_len(const char *s, size_t max_len) {
    if (!s || max_len == 0) return 0;
    size_t len = strlen(s);
    if (len <= max_len) return len;
    size_t cut = max_len;
    while (cut > 0 && ((unsigned char)s[cut] & 0xC0u) == 0x80u) {
        cut--;
    }
    return cut;
}

static void sm_log_cstr(const char *msg) {
    if (!msg) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm gmt;
    gmtime_r(&tv.tv_sec, &gmt);
    char ts[48];
    snprintf(ts, sizeof(ts), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
             gmt.tm_year + 1900, gmt.tm_mon + 1, gmt.tm_mday,
             gmt.tm_hour, gmt.tm_min, gmt.tm_sec, (int)(tv.tv_usec / 1000));
    const char *path = sm_log_path_ns().fileSystemRepresentation;
    pthread_mutex_lock(&g_log_mu);
    struct stat st;
    if (stat(path, &st) == 0 && st.st_size >= kLogRotateBytes) {
        char bak[2048];
        snprintf(bak, sizeof(bak), "%s.1", path);
        rename(path, bak);
    }
    FILE *f = fopen(path, "ab");
    if (f) {
        fprintf(f, "%s %s\n", ts, msg);
        fclose(f);
    }
    pthread_mutex_unlock(&g_log_mu);
}

void sm_host_log(const uint8_t *msg, size_t len) {
    if (!msg || len == 0) return;
    char *buf = (char *)malloc(len + 1);
    if (!buf) return;
    memcpy(buf, msg, len);
    buf[len] = '\0';
    sm_log_cstr(buf);
    free(buf);
}

static void sm_log_fmt(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void sm_log_fmt(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    sm_log_cstr(s.UTF8String);
}

// -----------------------------------------------------------------------------
// Thread-safe event queue + wakeup pipe for Blood Runner's Shell.fd
// -----------------------------------------------------------------------------
typedef struct SmEvent {
    int32_t kind;
    int32_t arg;
    uint64_t gen;
    char text[512];
} SmEvent;

#define SM_EV_CAP 128

static pthread_mutex_t g_ev_mu = PTHREAD_MUTEX_INITIALIZER;
static SmEvent g_ev_q[SM_EV_CAP];
static uint32_t g_ev_head = 0;
static uint32_t g_ev_tail = 0;
static int g_wake_r = -1;
static int g_wake_w = -1;

static void post_appkit_wakeup(void) {
    if (!NSApp) return;
    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                     location:NSZeroPoint
                                modifierFlags:0
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:0
                                        data1:0
                                        data2:0];
    if (ev) [NSApp postEvent:ev atStart:NO];
}

static void push_event(int32_t kind, uint64_t gen, int32_t arg, const char *text) {
    pthread_mutex_lock(&g_ev_mu);
    uint32_t next = (g_ev_head + 1u) % SM_EV_CAP;
    if (next == g_ev_tail) {
        g_ev_tail = (g_ev_tail + 1u) % SM_EV_CAP;
    }
    SmEvent *e = &g_ev_q[g_ev_head];
    e->kind = kind;
    e->gen = gen;
    e->arg = arg;
    if (text && text[0]) {
        size_t n = sm_utf8_safe_len(text, sizeof(e->text) - 1);
        if (n > 0) memcpy(e->text, text, n);
        e->text[n] = '\0';
    } else {
        e->text[0] = '\0';
    }
    g_ev_head = next;
    pthread_mutex_unlock(&g_ev_mu);

    if (g_wake_w >= 0) {
        uint8_t b = 1;
        ssize_t ignored = write(g_wake_w, &b, 1);
        (void)ignored;
    }
    post_appkit_wakeup();
}

int32_t sm_host_wake_fd(void) {
    return g_wake_r;
}

int32_t sm_host_poll_event(int32_t *ev_kind, uint64_t *ev_gen, int32_t *ev_arg,
                           uint8_t *text_out, size_t text_cap) {
    pthread_mutex_lock(&g_ev_mu);
    if (g_ev_head == g_ev_tail) {
        if (g_wake_r >= 0) {
            uint8_t drain[64];
            while (read(g_wake_r, drain, sizeof(drain)) > 0) {}
        }
        pthread_mutex_unlock(&g_ev_mu);
        return 0;
    }
    SmEvent e = g_ev_q[g_ev_tail];
    g_ev_tail = (g_ev_tail + 1u) % SM_EV_CAP;
    if (g_ev_head == g_ev_tail && g_wake_r >= 0) {
        uint8_t drain[64];
        while (read(g_wake_r, drain, sizeof(drain)) > 0) {}
    }
    pthread_mutex_unlock(&g_ev_mu);

    if (ev_kind) *ev_kind = e.kind;
    if (ev_gen) *ev_gen = e.gen;
    if (ev_arg) *ev_arg = e.arg;
    if (text_out && text_cap > 0) {
        size_t len = sm_utf8_safe_len(e.text, text_cap);
        if (len > 0) memcpy(text_out, e.text, len);
        return (int32_t)len;
    }
    return 0;
}

// -----------------------------------------------------------------------------
// Liquid Glass Metal Rim Shader (Blood Hex presets + Custom RGB + Glow Gain)
// Adapted from Hex (hex_hud.metal) — https://github.com/anomalyco/hex
// Copyright (c) 2026 Christopher Langton, licensed under the MIT License.
// Summon adds SM_RIM_CUSTOM (51) RGB tinting and glow_gain intensity scaling.
// -----------------------------------------------------------------------------
typedef struct SmRimUniforms {
    float canvas_w, canvas_h, cx, cy;
    float pill_w, pill_h, radius, dpp;
    float sanguine_w, strength, zoom, voice;
    float pulse, phase, dock_t, sent_w;
    float sent_voice, amber_w, alpha;
    int32_t rim_mat;
    float custom_r, custom_g, custom_b, glow_gain;
} SmRimUniforms;

_Static_assert(sizeof(SmRimUniforms) == 96, "SmRimUniforms must be 96 bytes");

static NSString *const kHexRimMetalSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"static inline float bell(float x) { return exp(-x * x); }\n"
"struct GlassLook {\n"
"    float line, line_w, glow, glow_w, bevel, bevel_w, men, chroma, irid, hair, quiet, pool;\n"
"};\n"
"static inline GlassLook glass_look(int m) {\n"
"    if (m == 15) return { 0.23, 0.95, 0.180, 6.4, 0.00, 0.0, 0.00, 0.00, 0.00, 0.30, 0.100, 0.00 };\n"
"    return { 0.34, 0.60, 0.065, 3.2, 0.00, 0.0, 0.00, 0.00, 0.00, 0.56, 0.008, 0.00 };\n"
"}\n"
"static inline float2 capsule_normal(float2 p, float2 half_sz) {\n"
"    float R = min(half_sz.x, half_sz.y);\n"
"    float2 k = min(float2(max(R * 0.90, 8.0)), max(half_sz * 0.72, float2(2.0)));\n"
"    float2 d_pos = max(half_sz - p, float2(0.0));\n"
"    float2 d_neg = max(half_sz + p, float2(0.0));\n"
"    float2 raw_n = exp(-d_pos / k) - exp(-d_neg / k);\n"
"    return raw_n / sqrt(dot(raw_n, raw_n) + 0.015);\n"
"}\n"
"static inline float rim_profile(float depth, float c, float w) {\n"
"    return bell((depth - c) / max(w, 1e-3));\n"
"}\n"
"static inline float2 orb_emitter(float s, float h, float perimeter) {\n"
"    float d = s - perimeter * round(s / perimeter);\n"
"    float flat = clamp(abs(d) - 1.570796327, 0.0, 2.0 * h);\n"
"    float angle = abs(d) - flat;\n"
"    return float2(h - flat + cos(angle), copysign(sin(angle), d));\n"
"}\n"
"static inline float dir_lobe(float2 q, float2 e, float w) {\n"
"    float2 d = q - e;\n"
"    return exp(-dot(d, d) / (w * w));\n"
"}\n"
"static inline float3 rim_spectrum(int mat, float depth, float2 q, float energy, float pulse,\n"
"                                  float dock, float cap, float lip, float hot, float cool,\n"
"                                  float3 pearl, float3 ice, float3 custom_rgb) {\n"
"    float power = hot + cool;\n"
"    float3 base = hot * pearl + cool * ice;\n"
"    if (mat == 46 || mat == 47) {\n"
"        bool broad = mat == 47;\n"
"        float skew = q.y * (broad ? .72f : .21f);\n"
"        float d = depth - .91f - skew;\n"
"        float shift = (broad ? .56f : .28f) + .15f * energy;\n"
"        float width = (broad ? 1.08f : .58f) + .14f * pulse;\n"
"        float3 split = float3(bell((d + shift) / width), bell(d / width), bell((d - shift) / width));\n"
"        float3 tint = mix(float3(1, .49, .15), float3(.12, .52, 1), smoothstep(-.52f, .58f, d));\n"
"        float3 light = mix(tint, split, .72f);\n"
"        float strength = dock * cap * (.42f + .39f * energy + .15f * pulse);\n"
"        return mix(base, power * light, strength);\n"
"    }\n"
"    float focus = bell((q.y + .46f - .81f * pulse) / .43f);\n"
"    if (mat == 51) {\n"
"        float3 deep = custom_rgb * 0.42f;\n"
"        float3 body = mix(deep, custom_rgb, 0.52f + 0.48f * bell((depth - 1.25f) / 1.52f));\n"
"        float3 highlight = mix(custom_rgb, float3(1.0f, 0.98f, 0.96f), 0.55f);\n"
"        float gleam = bell((depth - .72f) / .39f) * focus * (.24f + .56f * pulse);\n"
"        return power * mix(body, highlight, gleam);\n"
"    }\n"
"    float skin = lip * (.32f + .68f * energy);\n"
"    float3 wine = float3(.63, .003, .027);\n"
"    float3 red = float3(1, .014, .044);\n"
"    if (mat == 48) {\n"
"        float3 ruby = mix(wine, red, .32f + .68f * skin);\n"
"        return power * mix(ruby, float3(1, .53, .43), .62f * skin * focus);\n"
"    }\n"
"    if (mat == 49) {\n"
"        float3 body = mix(wine, red, .59f + .41f * bell((depth - 1.25f) / 1.52f));\n"
"        float gleam = bell((depth - .72f) / .39f) * focus * (.21f + .55f * pulse);\n"
"        return power * mix(body, float3(1, .39, .24), gleam);\n"
"    }\n"
"    float flash = bell((q.y - .56f + 1.16f * pulse) / .61f);\n"
"    float3 fire = mix(float3(.91, .006, .028), float3(1, .17, .032), flash);\n"
"    return power * mix(fire, float3(1, .76, .56), skin * flash * .85f);\n"
"}\n"
"static inline float4 liquid_glass_rim(float2 p, float2 half_sz, float signed_depth, float aa, int mat, float voice) {\n"
"    float depth = max(0.0, signed_depth);\n"
"    GlassLook g = glass_look(mat);\n"
"    float2 uv = p / max(half_sz, float2(0.5));\n"
"    float2 n = capsule_normal(p, half_sz);\n"
"    const float2 L = float2(-0.7809, -0.6247);\n"
"    float facing = dot(n, L);\n"
"    float along = dot(uv, L);\n"
"    float key = pow(saturate(facing), 3.4) * smoothstep(0.15, 1.0, along);\n"
"    float bounce = pow(saturate(-facing), 3.8) * smoothstep(0.15, 1.0, -along) * 0.55;\n"
"    float dirw = max(key, bounce);\n"
"    float lit = dirw + g.quiet;\n"
"    float v = saturate(voice);\n"
"    float vlum = 1.0 + 0.30 * v;\n"
"    float lw = g.line_w;\n"
"    float lc = 0.42 + 0.55 * lw;\n"
"    float lsig = 0.48 * lw + 0.5 * aa;\n"
"    float line = rim_profile(depth, lc, lsig);\n"
"    float gw = max(g.glow_w, 0.5);\n"
"    float glow = exp(-depth / (0.36 * gw)) * (1.0 - exp(-depth / max(0.35, aa)));\n"
"    float glow_dir = 0.10 + 0.90 * saturate(key + 0.85 * bounce);\n"
"    float3 rgb = float3(line * (g.line * lit) * vlum + g.glow * glow * glow_dir * (1.0 + 0.45 * v));\n"
"    float hair = g.hair * (1.0 - smoothstep(0.0, 0.42 + aa, depth));\n"
"    float alpha = saturate(hair + max(rgb.r, max(rgb.g, rgb.b)));\n"
"    return float4(rgb, alpha);\n"
"}\n"
"static inline float4 orb_wrap_optics(float2 p, float2 half_sz, float depth, float aa, int mat,\n"
"                                     float voice, float pulse, float phase, float dock_t, float zoom,\n"
"                                     bool left_dock, float3 custom_rgb) {\n"
"    const float pi = 3.141592654;\n"
"    float z = clamp(zoom, 0.5, 4.0);\n"
"    float radius = max(min(half_sz.x, half_sz.y), 1.0);\n"
"    float2 q = p / radius;\n"
"    float2 orbit_q = left_dock ? -q : q;\n"
"    float dock_x = left_dock ? -q.x : q.x;\n"
"    float fh = max(half_sz.x - radius, 0.0);\n"
"    float h = fh / radius;\n"
"    float perimeter = 2.0 * pi + 4.0 * h;\n"
"    float open = smoothstep(0.0, 26.0 * z, fh);\n"
"    float dock = saturate(dock_t);\n"
"    float v = smoothstep(0.03, 0.92, voice);\n"
"    float syl = saturate(pulse);\n"
"    float energy = 0.55 * v + 0.45 * syl;\n"
"    int m = mat - 26;\n"
"    bool is_whisper_core = (m == 1 || m == 3 || mat >= 46);\n"
"    bool is_subtle_in = (m == 2 || m == 3);\n"
"    bool is_warm = (m == 4);\n"
"    bool is_cool = (m == 5);\n"
"    float a = phase - (2.0 * pi) * round(phase / (2.0 * pi));\n"
"    float s = a * (perimeter / (2.0 * pi));\n"
"    float st = 0.44 + 0.13 * energy;\n"
"    float w0 = 0.32 + 0.09 * energy;\n"
"    float w1 = 0.45 + 0.12 * energy;\n"
"    float w2 = 0.59 + 0.15 * energy;\n"
"    float wrap_hot = 0.0, wrap_cool = 0.0;\n"
"    if (depth < 3.05 * z && dock < 1.0) {\n"
"        float c0 = dir_lobe(orbit_q, orb_emitter(s, h, perimeter), w0);\n"
"        float c1 = dir_lobe(orbit_q, orb_emitter(s - st, h, perimeter), w1);\n"
"        float c2 = dir_lobe(orbit_q, orb_emitter(s - 2.0 * st, h, perimeter), w2);\n"
"        wrap_hot = 0.86 * c0;\n"
"        wrap_cool = 0.40 * c1 + 0.18 * c2;\n"
"    }\n"
"    float dx_from_cap = max(0.0, h - dock_x);\n"
"    float right_cap = smoothstep(h - 0.95, h + 0.95, dock_x);\n"
"    float right_apex = exp(-0.54 * q.y * q.y) * right_cap;\n"
"    float cap_tail = exp(-dx_from_cap / (1.28 + 0.48 * energy));\n"
"    float bar_tail = exp(-dx_from_cap / (2.25 + 0.70 * energy));\n"
"    float dock_hot = 0.64 * right_apex + 0.28 * cap_tail;\n"
"    float dock_cool = 0.50 * cap_tail + 0.14 * bar_tail;\n"
"    float rim_hot = mix(wrap_hot, dock_hot, dock);\n"
"    float rim_cool = mix(wrap_cool, dock_cool, dock);\n"
"    float lip = rim_profile(depth, 0.72 * z, (0.42 + 0.09 * syl) * z + 0.65 * aa);\n"
"    float bevel = rim_profile(depth, 1.38 * z, (0.86 + 0.22 * syl) * z + aa);\n"
"    float window = 1.0 - smoothstep(2.10 * z, 3.05 * z, depth);\n"
"    float band = (0.88 * lip + 0.36 * bevel) * window;\n"
"    float2 key_delta = q + float2(h + 0.707107, 0.707107);\n"
"    float key = exp(-1.24 * dot(key_delta, key_delta));\n"
"    float spec = (0.032 + 0.20 * key) * lip;\n"
"    float rim_k = mix(1.26, is_subtle_in ? 0.94 : 0.88, dock);\n"
"    float bleed_k = is_subtle_in ? 0.26 : 0.58;\n"
"    float peak_k = mix(0.58, is_subtle_in ? 0.78 : 0.82, dock);\n"
"    float wrap_flash = open * (1.0 - dock) * 0.28;\n"
"    float rim_amp = mix(0.24 + 0.58 * v + 0.52 * syl + wrap_flash, 0.26 + 0.42 * v + 0.56 * syl, dock) * rim_k;\n"
"    float hot = rim_hot * band * rim_amp;\n"
"    float cool = rim_cool * band * rim_amp;\n"
"    float orb_fade = (1.0 - dock) * (1.0 - smoothstep(0.0, 14.0 * z, fh));\n"
"    float orb_fill = 0.0;\n"
"    if (orb_fade > 0.001 && is_whisper_core) {\n"
"        float r2 = dot(q, q);\n"
"        orb_fill = (0.001 + 0.022 * (0.52 * v + 0.48 * syl)) * exp(-1.35 * r2) * orb_fade;\n"
"    }\n"
"    float dock_inner = 0.0;\n"
"    if (dock > 0.001) {\n"
"        float depth_reach = (3.6 + 3.6 * cap_tail) + 1.8 * energy;\n"
"        float wall_sheen = exp(-depth / (depth_reach * z));\n"
"        dock_inner = (0.014 + 0.095 * v + 0.105 * syl) * wall_sheen * (cap_tail * cap_tail) * bleed_k * dock;\n"
"    }\n"
"    hot += 0.42 * orb_fill + 0.36 * dock_inner;\n"
"    cool += 0.66 * orb_fill + 0.74 * dock_inner;\n"
"    float3 pearl = is_warm ? float3(1.00, 0.956, 0.855) : (is_cool ? float3(0.95, 0.985, 1.00) : float3(1.00, 0.996, 0.99));\n"
"    float3 ice = is_warm ? float3(0.42, 0.90, 0.94) : (is_cool ? float3(0.54, 0.82, 1.00) : float3(0.78, 0.90, 1.00));\n"
"    float3 emission = pearl * hot + ice * cool;\n"
"    if (mat >= 46) {\n"
"        if (mat == 49 || mat == 50 || mat == 51) {\n"
"            float bounce = bell((depth / z - 1.62f) / (mat == 49 || mat == 51 ? 3.65f : 2.75f));\n"
"            hot += bounce * dock * cap_tail * cap_tail * (.048f + .22f * energy + .12f * syl);\n"
"        }\n"
"        emission = rim_spectrum(mat, depth / z, q, energy, syl, dock, cap_tail, lip, hot, cool, pearl, ice, custom_rgb);\n"
"    }\n"
"    float3 glint = (mat == 51) ? mix(custom_rgb, float3(1.0f), 0.35f) : (mat >= 48 ? float3(1, .19, .23) : float3(.97, .98, 1));\n"
"    if (mat >= 48) {\n"
"        spec += lip * (.065f + .095f * orb_fade);\n"
"        float3 tail_c = (mat == 51) ? (custom_rgb * 0.14f) : float3(.10, .045, .023);\n"
"        emission += tail_c * wrap_hot * band * energy * (1.f - dock);\n"
"    }\n"
"    float3 rgb = glint * spec + emission;\n"
"    float power = spec + hot + cool;\n"
"    float knee = power / peak_k;\n"
"    float gain = smoothstep(-aa, 1.55 * aa, depth) * rsqrt(1.0 + knee * knee);\n"
"    float hair = 0.54 * (1.0 - smoothstep(0.0, 0.42 * z + aa, depth));\n"
"    float opacity = power * gain;\n"
"    return float4(rgb * gain, opacity + hair * (1.0 - opacity));\n"
"}\n"
"struct RimState {\n"
"    float canvas_w, canvas_h, cx, cy;\n"
"    float pill_w, pill_h, radius, dpp;\n"
"    float sanguine_w, strength, zoom, voice;\n"
"    float pulse, phase, dock_t, sent_w;\n"
"    float sent_voice, amber_w, alpha;\n"
"    int rim_mat;\n"
"    float custom_r, custom_g, custom_b, glow_gain;\n"
"};\n"
"struct RimVOut { float4 pos [[position]]; };\n"
"vertex RimVOut rim_vs(uint i [[vertex_id]]) {\n"
"    return { float4(i == 1 ? 3.f : -1.f, i == 2 ? 3.f : -1.f, 0.f, 1.f) };\n"
"}\n"
"fragment float4 rim_fs(RimVOut in [[stage_in]], constant RimState &u [[buffer(0)]]) {\n"
"    if (u.alpha <= 0.002f) return 0.f;\n"
"    float3 custom_rgb = float3(u.custom_r, u.custom_g, u.custom_b);\n"
"    float2 px = in.pos.xy / u.dpp;\n"
"    float2 half_sz = max(0.5f * float2(u.pill_w, u.pill_h), 1.f);\n"
"    float radius = clamp(u.radius, 1.f, min(half_sz.x, half_sz.y));\n"
"    float2 p = px - float2(u.cx, u.cy);\n"
"    float2 k = abs(p) - half_sz + radius;\n"
"    float d = length(max(k, 0.f)) + min(max(k.x, k.y), 0.f) - radius;\n"
"    float aa = 0.75f / u.dpp;\n"
"    float coverage = saturate(0.5f - d / (2.f * aa)) * u.alpha;\n"
"    if (coverage <= 0.f) return 0.f;\n"
"    float heat = u.sanguine_w;\n"
"    float amber = u.amber_w;\n"
"    float left = 1.f - smoothstep(radius - half_sz.x, radius - half_sz.x + 64.f, p.x);\n"
"    float cool = (1.f - heat) * (1.f - 0.62f * amber * left);\n"
"    float4 light = 0.f;\n"
"    float g_gain = clamp(u.glow_gain, 0.4f, 2.0f);\n"
"    if (heat > 0.f) {\n"
"        light += orb_wrap_optics(p, half_sz, -d, aa, u.rim_mat, u.voice, u.pulse, u.phase, u.dock_t, u.zoom, true, custom_rgb)\n"
"               * heat * u.strength * g_gain;\n"
"    }\n"
"    if (cool > 0.f) {\n"
"        light += liquid_glass_rim(p, half_sz, -d, aa, 15, 0.f) * cool;\n"
"    }\n"
"    if (amber > 0.f) {\n"
"        float4 glow = orb_wrap_optics(p, half_sz, -d, aa, 27, 0.34f, 0.10f, 0.f, 1.f, 1.f, true, custom_rgb);\n"
"        light += float4(glow.rgb * float3(1.f, 0.46f, 0.07f), 0.8f * glow.a) * amber * 1.1f;\n"
"    }\n"
"    if (u.sent_w > 0.f) {\n"
"        float4 kiss = orb_wrap_optics(p, half_sz, -d, aa, 27, u.sent_voice, u.sent_voice, 0.f, 1.f, u.zoom, true, custom_rgb);\n"
"        light += float4(kiss.rgb * float3(0.13f, 0.92f, 0.42f), 0.8f * kiss.a) * u.sent_w;\n"
"    }\n"
"    float noise = (fract(52.9829189f * fract(dot(in.pos.xy, float2(0.06711056f, 0.00583715f)))) - 0.5f) / 255.f;\n"
"    float3 rgb = saturate(light.rgb + noise * (0.06f + sqrt(saturate(light.rgb)))) * coverage;\n"
"    float peak = max(rgb.r, max(rgb.g, rgb.b));\n"
"    peak = peak <= 0.0031308f ? peak * 12.92f : 1.055f * pow(peak, 1.f / 2.4f) - 0.055f;\n"
"    if (peak < 0.5f / 255.f) { rgb = 0.f; peak = 0.f; }\n"
"    return float4(rgb, max(saturate(light.a) * coverage, peak));\n"
"}\n";

@interface SMRimMetalView : NSView
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipeline;
- (void)renderUniforms:(SmRimUniforms *)u withCommitWait:(BOOL)syncPresent;
@end

@implementation SMRimMetalView

- (CALayer *)makeBackingLayer {
    return [CAMetalLayer layer];
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (!self) return nil;
    self.wantsLayer = YES;
    _device = MTLCreateSystemDefaultDevice();
    _queue = [_device newCommandQueue];
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    ml.device = _device;
    ml.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    ml.opaque = NO;
    ml.framebufferOnly = YES;
    ml.presentsWithTransaction = YES;
    ml.allowsNextDrawableTimeout = YES;
    ml.backgroundColor = NSColor.clearColor.CGColor;
    CGFloat scale = NSScreen.mainScreen.backingScaleFactor;
    if (scale < 1.0) scale = 2.0;
    ml.contentsScale = scale;
    ml.drawableSize = CGSizeMake(round(frameRect.size.width * scale), round(frameRect.size.height * scale));

    if (_device) {
        __weak typeof(self) weakSelf = self;
        id<MTLDevice> dev = _device;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:kHexRimMetalSource options:nil error:&err];
            if (!lib) {
                sm_log_fmt(@"hud_metal_err lib=%@", err.localizedDescription ?: @"unknown");
                return;
            }
            id<MTLFunction> vs = [lib newFunctionWithName:@"rim_vs"];
            id<MTLFunction> fs = [lib newFunctionWithName:@"rim_fs"];
            MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
            desc.vertexFunction = vs;
            desc.fragmentFunction = fs;
            MTLRenderPipelineColorAttachmentDescriptor *att = desc.colorAttachments[0];
            att.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
            att.blendingEnabled = YES;
            att.rgbBlendOperation = MTLBlendOperationAdd;
            att.alphaBlendOperation = MTLBlendOperationAdd;
            att.sourceRGBBlendFactor = MTLBlendFactorOne;
            att.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            att.sourceAlphaBlendFactor = MTLBlendFactorOne;
            att.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
            if (!pso) {
                sm_log_fmt(@"hud_metal_err pso=%@", err.localizedDescription ?: @"unknown");
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                s.pipeline = pso;
                sm_log_fmt(@"hud_metal_ready device=%@", dev.name);
            });
        });
    }
    return self;
}

- (void)renderUniforms:(SmRimUniforms *)u withCommitWait:(BOOL)syncPresent {
    if (!_pipeline || !_queue) return;
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    CGFloat scale = self.window.backingScaleFactor;
    if (scale < 1.0) scale = NSScreen.mainScreen.backingScaleFactor;
    if (scale < 1.0) scale = 2.0;
    CGSize want = CGSizeMake(round(kCanvasW * scale), round(kCanvasH * scale));
    if (!CGSizeEqualToSize(ml.drawableSize, want)) {
        ml.contentsScale = scale;
        ml.drawableSize = want;
    }
    u->canvas_w = (float)kCanvasW;
    u->canvas_h = (float)kCanvasH;
    u->dpp = (float)scale;

    id<CAMetalDrawable> drawable = [ml nextDrawable];
    if (!drawable) return;

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);

    id<MTLCommandBuffer> cmd = [_queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:_pipeline];
    [enc setFragmentBytes:u length:sizeof(SmRimUniforms) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    if (syncPresent) {
        [cmd commit];
        [cmd waitUntilScheduled];
        [drawable present];
    } else {
        [cmd presentDrawable:drawable];
        [cmd commit];
    }
}

@end

// -----------------------------------------------------------------------------
// Fixed-size 588x120 120Hz ProMotion Liquid Glass HUD Controller
// -----------------------------------------------------------------------------
@interface SMHudController : NSObject {
    SmHudSpring _spring;
    uint64_t _animGen;
    BOOL _visible;
    BOOL _hasIcon;
    BOOL _listening;
    CFTimeInterval _lastTime;
    id _displayLink;
    NSTimer *_fallbackTimer;
}
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSView *rootView;
@property (nonatomic, strong) NSView *glassPill;
@property (nonatomic, strong) NSView *contentHost;
@property (nonatomic, strong) SMRimMetalView *rimView;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *textLabel;
@property (nonatomic, assign) int32_t rimMat;
@property (nonatomic, assign) float customR;
@property (nonatomic, assign) float customG;
@property (nonatomic, assign) float customB;
@property (nonatomic, assign) float glowGain;
@property (nonatomic, assign) int32_t hudPos;

- (void)prewarm;
- (void)setLevel:(float)lvl;
- (void)armListen;
- (void)updatePrimary:(NSString *)primary secondary:(NSString *)secondary;
- (void)showSnapTitle:(NSString *)title secondary:(NSString *)secondary icon:(NSImage *)icon;
- (void)showNoMatchHeard:(NSString *)heard;
- (void)cancelHide;
- (void)runPreview;
@end

static SMHudController *g_hud = nil;
static _Atomic(float) g_hud_level = 0.0f;

static float sm_clamp01(float v, float fallback) {
    if (!isfinite(v)) return fallback;
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

static void init_spring_state(SmHudSpring *s, int32_t rim) {
    memset(s, 0, sizeof(*s));
    s->pill_w = (float)kOrbW;
    s->target_w = (float)kOrbW;
    s->reveal = 0.0f;
    s->target_reveal = 0.0f;
    s->slide_y = -6.0f;
    s->target_slide_y = -6.0f;
    s->sanguine_w = 1.0f;
    s->target_sanguine = 1.0f;
    s->rim_mat = rim;
    s->active = 0;
}

static void apply_glass_kvc(NSView *gv, id val, NSString *key, NSString *setterName) {
    SEL sel = NSSelectorFromString(setterName);
    if (!sel || ![gv respondsToSelector:sel]) return;
    @try {
        [gv setValue:val forKey:key];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

@implementation SMHudController

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    _rimMat = SM_RIM_SANGUINE;
    _customR = 0.16f;
    _customG = 0.86f;
    _customB = 0.62f;
    _glowGain = 1.0f;
    _hudPos = 0;
    init_spring_state(&_spring, _rimMat);
    atomic_store(&g_hud_level, 0.0f);

    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, kCanvasW, kCanvasH)
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = NO;
    _panel.ignoresMouseEvents = YES;
    _panel.floatingPanel = YES;
    _panel.level = NSStatusWindowLevel;
    _panel.hidesOnDeactivate = NO;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorIgnoresCycle |
                                NSWindowCollectionBehaviorStationary;

    _rootView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kCanvasW, kCanvasH)];
    _rootView.wantsLayer = YES;
    _rootView.layer.backgroundColor = NSColor.clearColor.CGColor;

    _contentHost = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kOrbW, kPillH)];
    _contentHost.wantsLayer = YES;
    _contentHost.layer.backgroundColor = NSColor.clearColor.CGColor;

    _iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(10, 9, 20, 20)];
    _iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    _iconView.hidden = YES;

    _textLabel = [NSTextField labelWithString:@""];
    _textLabel.frame = NSMakeRect(15, 9, 10, 20);
    _textLabel.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightMedium];
    _textLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.96];
    _textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _textLabel.alignment = NSTextAlignmentLeft;
    _textLabel.alphaValue = 0.0;

    [_contentHost addSubview:_iconView];
    [_contentHost addSubview:_textLabel];

    NSRect startPill = NSMakeRect((kCanvasW - kOrbW) * 0.5, kCanvasH - kRestCY - kPillH * 0.5, kOrbW, kPillH);
    Class glassCls = NSClassFromString(@"NSGlassEffectView");
    if (glassCls && [glassCls isSubclassOfClass:[NSView class]]) {
        NSView *gv = [[glassCls alloc] initWithFrame:startPill];
        apply_glass_kvc(gv, @(kPillH * 0.5), @"cornerRadius", @"setCornerRadius:");
        apply_glass_kvc(gv, [NSColor colorWithRed:0.04 green:0.04 blue:0.05 alpha:0.74], @"tintColor", @"setTintColor:");
        if ([gv respondsToSelector:NSSelectorFromString(@"setContentView:")]) {
            apply_glass_kvc(gv, _contentHost, @"contentView", @"setContentView:");
        } else {
            [gv addSubview:_contentHost];
        }
        _glassPill = gv;
    } else {
        NSVisualEffectView *ve = [[NSVisualEffectView alloc] initWithFrame:startPill];
        ve.material = NSVisualEffectMaterialHUDWindow;
        ve.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        ve.state = NSVisualEffectStateActive;
        ve.wantsLayer = YES;
        ve.layer.cornerRadius = kPillH * 0.5;
        ve.layer.masksToBounds = YES;
        [ve addSubview:_contentHost];
        _glassPill = ve;
    }

    _rimView = [[SMRimMetalView alloc] initWithFrame:NSMakeRect(0, 0, kCanvasW, kCanvasH)];

    [_rootView addSubview:_glassPill];
    [_rootView addSubview:_rimView];
    _panel.contentView = _rootView;
    _panel.alphaValue = 1.0;

    if ([_panel respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
        CADisplayLink *dl = [_panel displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
        if (@available(macOS 14.0, *)) {
            dl.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
        }
        dl.paused = YES;
        [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        _displayLink = dl;
    }
    return self;
}

- (void)repositionForPointer {
    NSPoint mouse = [NSEvent mouseLocation];
    NSScreen *screen = nil;
    for (NSScreen *s in NSScreen.screens) {
        if (NSPointInRect(mouse, s.frame)) { screen = s; break; }
    }
    if (!screen) screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (!screen) return;
    NSRect frame = screen.frame;
    NSRect vis = screen.visibleFrame;
    CGFloat x = round(frame.origin.x + frame.size.width * 0.5 - kCanvasW * 0.5);
    CGFloat y = (_hudPos == 1)
        ? round(NSMinY(vis) + 12.0)
        : round(NSMaxY(vis) - kCanvasH - 4.0);
    [_panel setFrameOrigin:NSMakePoint(x, y)];
}

- (void)prewarm {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self repositionForPointer];
        self->_panel.alphaValue = 0.0;
        [self->_panel orderFrontRegardless];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self->_visible) {
                [self->_panel orderOut:nil];
                self->_panel.alphaValue = 1.0;
            }
        });
    });
}

- (void)setLevel:(float)lvl {
    if (!isfinite(lvl)) lvl = 0.0f;
    if (lvl < 0.0f) lvl = 0.0f;
    if (lvl > 1.0f) lvl = 1.0f;
    atomic_store(&g_hud_level, lvl);
}

- (void)startDisplayLoop {
    _lastTime = CACurrentMediaTime();
    if (!_visible) {
        _visible = YES;
        [self repositionForPointer];
        _panel.alphaValue = 1.0;
        [_panel orderFrontRegardless];
    } else if (!_panel.isVisible) {
        _panel.alphaValue = 1.0;
        [_panel orderFrontRegardless];
    }
    if (_displayLink) {
        CADisplayLink *dl = (CADisplayLink *)_displayLink;
        if (dl.paused) dl.paused = NO;
    } else if (!_fallbackTimer) {
        _fallbackTimer = [NSTimer timerWithTimeInterval:1.0 / 120.0
                                                 target:self
                                               selector:@selector(onFallbackTick)
                                               userInfo:nil
                                                repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_fallbackTimer forMode:NSRunLoopCommonModes];
    }
    [self stepAndRenderWithDt:1.0f / 120.0f];
}

- (void)stopDisplayLoop {
    if (_displayLink) {
        ((CADisplayLink *)_displayLink).paused = YES;
    }
    if (_fallbackTimer) {
        [_fallbackTimer invalidate];
        _fallbackTimer = nil;
    }
    _visible = NO;
    [_panel orderOut:nil];
}

- (void)onDisplayLink:(id)sender {
    (void)sender;
    CFTimeInterval now = CACurrentMediaTime();
    float dt = (float)(now - _lastTime);
    _lastTime = now;
    if (dt < 0.001f) dt = 0.001f;
    if (dt > 0.05f) dt = 0.05f;
    [self stepAndRenderWithDt:dt];
}

- (void)onFallbackTick {
    [self onDisplayLink:nil];
}

- (void)stepAndRenderWithDt:(float)dt {
    _spring.target_level = atomic_load(&g_hud_level);
    _spring.rim_mat = _rimMat;
    sm_hud_spring_step(&_spring, dt);

    CGFloat pillW = (CGFloat)(_spring.pill_w < (float)kOrbW ? (float)kOrbW : _spring.pill_w);
    CGFloat alpha = (CGFloat)(_spring.reveal < 0.0f ? 0.0f : (_spring.reveal > 1.0f ? 1.0f : _spring.reveal));
    CGFloat cx = kCanvasW * 0.5;
    CGFloat cy = (_hudPos == 1)
        ? ((kCanvasH - kRestCY) - (CGFloat)_spring.slide_y)
        : (kRestCY + (CGFloat)_spring.slide_y);
    CGFloat appKitY = kCanvasH - cy - kPillH * 0.5;

    SmRimUniforms u;
    memset(&u, 0, sizeof(u));
    u.cx = (float)cx;
    u.cy = (float)cy;
    u.pill_w = (float)pillW;
    u.pill_h = (float)kPillH;
    u.radius = (float)(kPillH * 0.5);
    u.sanguine_w = _spring.sanguine_w;
    u.strength = 1.0f;
    u.zoom = 1.0f;
    u.voice = _spring.voice < 0.08f ? 0.08f : _spring.voice;
    u.pulse = _spring.pulse < 0.05f ? 0.05f : _spring.pulse;
    u.phase = _spring.phase;
    u.dock_t = _spring.dock_t;
    u.sent_w = _spring.sent_w;
    u.sent_voice = _spring.sent_voice;
    u.amber_w = _spring.amber_w;
    u.alpha = (float)alpha;
    u.rim_mat = _spring.rim_mat;
    u.custom_r = _customR;
    u.custom_g = _customG;
    u.custom_b = _customB;
    u.glow_gain = _glowGain;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    NSRect pillRect = NSMakeRect(cx - pillW * 0.5, appKitY, pillW, kPillH);
    _glassPill.frame = pillRect;
    _glassPill.alphaValue = alpha;
    _contentHost.frame = NSMakeRect(0, 0, pillW, kPillH);

    CGFloat leftPad = _hasIcon ? 36.0 : 15.0;
    CGFloat rightPad = 15.0;
    CGFloat labelW = pillW - leftPad - rightPad;
    if (labelW < 0.0) labelW = 0.0;
    _iconView.frame = NSMakeRect(10.0, 9.0, 20.0, 20.0);
    _textLabel.frame = NSMakeRect(leftPad, 9.0, labelW, 20.0);
    CGFloat textAlpha = (pillW <= 54.0) ? 0.0 : ((pillW - 54.0) / 42.0);
    if (textAlpha > 1.0) textAlpha = 1.0;
    _textLabel.alphaValue = textAlpha * alpha;
    _iconView.alphaValue = (_hasIcon ? textAlpha : 0.0) * alpha;

    [_rimView renderUniforms:&u withCommitWait:YES];
    [CATransaction commit];

    if (_spring.active == 0 && _spring.target_reveal <= 0.001f && _spring.reveal < 0.004f) {
        [self stopDisplayLoop];
    }
}

- (CGFloat)setAttributedPrimary:(NSString *)primary secondary:(NSString *)secondary {
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    NSDictionary *pAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.96]
    };
    if (primary.length > 0) {
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:primary attributes:pAttrs]];
    }
    if (secondary.length > 0) {
        NSDictionary *sAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.56]
        };
        NSString *tail = (primary.length > 0) ? [NSString stringWithFormat:@"  ·  %@", secondary] : secondary;
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:tail attributes:sAttrs]];
    }
    _textLabel.attributedStringValue = out;
    return ceil(out.size.width);
}

- (void)armListen {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_listening = YES;
        self->_animGen++;
        uint64_t gen = self->_animGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self->_animGen != gen) return;
            self->_hasIcon = NO;
            self->_iconView.hidden = YES;
            self->_textLabel.stringValue = @"";
            if (!self->_visible) {
                self->_spring.pill_w = (float)kOrbW;
                self->_spring.pill_w_vel = 0.0f;
                self->_spring.dock_t = 0.0f;
                self->_spring.reveal = 0.0f;
                self->_spring.reveal_vel = 0.0f;
                self->_spring.slide_y = -6.0f;
                self->_spring.slide_y_vel = 0.0f;
                self->_spring.sanguine_w = 1.0f;
                self->_spring.sent_w = 0.0f;
                self->_spring.amber_w = 0.0f;
                self->_spring.voice = 0.14f;
                self->_spring.pulse = 0.12f;
            }
            self->_spring.target_w = (float)kOrbW;
            self->_spring.target_reveal = 1.0f;
            self->_spring.target_slide_y = 0.0f;
            self->_spring.target_sanguine = 1.0f;
            self->_spring.target_sent = 0.0f;
            self->_spring.target_amber = 0.0f;
            self->_spring.active = 1;
            [self startDisplayLoop];
        });
    });
}

- (void)updatePrimary:(NSString *)primary secondary:(NSString *)secondary {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_animGen++;
        self->_hasIcon = NO;
        self->_iconView.hidden = YES;
        self->_spring.target_reveal = 1.0f;
        self->_spring.target_slide_y = 0.0f;
        self->_spring.target_sanguine = 1.0f;
        self->_spring.target_sent = 0.0f;
        self->_spring.target_amber = 0.0f;
        self->_spring.active = 1;

        NSString *clean = [primary stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (clean.length == 0) {
            self->_textLabel.stringValue = @"";
            self->_spring.target_w = (float)kOrbW;
        } else {
            CGFloat textW = [self setAttributedPrimary:clean secondary:secondary];
            CGFloat want = textW + 34.0;
            if (want < 128.0) want = 128.0;
            if (want > 380.0) want = 380.0;
            self->_spring.target_w = (float)want;
        }
        [self startDisplayLoop];
    });
}

- (void)scheduleSpringCloseAfter:(double)hold gen:(uint64_t)gen {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_animGen != gen) return;
        self->_spring.target_reveal = 0.0f;
        self->_spring.target_slide_y = -5.0f;
        self->_spring.active = 1;
        [self startDisplayLoop];
    });
}

- (void)showSnapTitle:(NSString *)title secondary:(NSString *)secondary icon:(NSImage *)icon {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_listening = NO;
        self->_animGen++;
        uint64_t gen = self->_animGen;
        self->_hasIcon = YES;
        self->_iconView.contentTintColor = nil;
        self->_iconView.image = icon;
        self->_iconView.hidden = NO;

        CGFloat textW = [self setAttributedPrimary:title secondary:secondary];
        CGFloat want = textW + (secondary.length > 0 ? 54.0 : 52.0);
        if (want < 124.0) want = 124.0;
        if (want > 400.0) want = 400.0;

        self->_spring.target_w = (float)want;
        self->_spring.target_reveal = 1.0f;
        self->_spring.target_slide_y = 0.0f;
        self->_spring.target_sanguine = 0.0f;
        self->_spring.target_amber = 0.0f;
        self->_spring.target_sent = 1.0f;
        self->_spring.sent_w = 1.0f;
        self->_spring.sent_voice = 0.90f;
        self->_spring.active = 1;
        [self startDisplayLoop];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self->_animGen != gen) return;
            self->_spring.target_sent = 0.45f;
        });
        [self scheduleSpringCloseAfter:0.88 gen:gen];
    });
}

- (void)showNoMatchHeard:(NSString *)heard {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_listening = NO;
        self->_animGen++;
        uint64_t gen = self->_animGen;
        self->_hasIcon = YES;
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightMedium];
        NSImage *sym = [[NSImage imageWithSystemSymbolName:@"waveform.slash" accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        self->_iconView.image = sym;
        self->_iconView.contentTintColor = [NSColor colorWithRed:1.0 green:0.62 blue:0.26 alpha:0.92];
        self->_iconView.hidden = NO;

        NSString *clean = [heard stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *sec = (clean.length == 0) ? @"" : [NSString stringWithFormat:@"\"%@\"", clean];
        CGFloat textW = [self setAttributedPrimary:@"No match" secondary:sec];
        CGFloat want = textW + 52.0;
        if (want < 136.0) want = 136.0;
        if (want > 340.0) want = 340.0;

        self->_spring.target_w = (float)want;
        self->_spring.target_reveal = 1.0f;
        self->_spring.target_slide_y = 0.0f;
        self->_spring.target_sanguine = 0.0f;
        self->_spring.target_sent = 0.0f;
        self->_spring.target_amber = 1.0f;
        self->_spring.amber_w = 1.0f;
        self->_spring.active = 1;
        [self startDisplayLoop];

        [self scheduleSpringCloseAfter:0.80 gen:gen];
    });
}

- (void)cancelHide {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_listening = NO;
        self->_animGen++;
        atomic_store(&g_hud_level, 0.0f);
        self->_spring.target_reveal = 0.0f;
        self->_spring.target_slide_y = -5.0f;
        self->_spring.active = 1;
        if (self->_visible) {
            [self startDisplayLoop];
        }
    });
}

- (void)runPreview {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_listening) return;
        self->_animGen++;
        uint64_t gen = self->_animGen;
        self->_hasIcon = NO;
        self->_iconView.hidden = YES;
        self->_textLabel.stringValue = @"";
        if (!self->_visible) {
            self->_spring.pill_w = (float)kOrbW;
            self->_spring.pill_w_vel = 0.0f;
            self->_spring.dock_t = 0.0f;
            self->_spring.reveal = 0.0f;
            self->_spring.reveal_vel = 0.0f;
            self->_spring.slide_y = -6.0f;
            self->_spring.slide_y_vel = 0.0f;
            self->_spring.sanguine_w = 1.0f;
            self->_spring.sent_w = 0.0f;
            self->_spring.amber_w = 0.0f;
        }
        self->_spring.target_w = (float)kOrbW;
        self->_spring.target_reveal = 1.0f;
        self->_spring.target_slide_y = 0.0f;
        self->_spring.target_sanguine = 1.0f;
        self->_spring.target_sent = 0.0f;
        self->_spring.target_amber = 0.0f;
        self->_spring.active = 1;
        [self startDisplayLoop];

        const struct { double t; float lvl; } pulses[] = {
            {0.06, 0.44f}, {0.18, 0.78f}, {0.32, 0.54f}, {0.48, 0.88f},
            {0.66, 0.62f}, {0.84, 0.90f}, {1.00, 0.46f}
        };
        for (size_t i = 0; i < sizeof(pulses) / sizeof(pulses[0]); i++) {
            float lvl = pulses[i].lvl;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pulses[i].t * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self->_animGen != gen) return;
                atomic_store(&g_hud_level, lvl);
            });
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.58 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self->_animGen != gen) return;
            CGFloat textW = [self setAttributedPrimary:@"obs" secondary:@"Obsidian"];
            CGFloat want = textW + 34.0;
            if (want < 128.0) want = 128.0;
            self->_spring.target_w = (float)want;
            self->_spring.active = 1;
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self->_animGen != gen) return;
            atomic_store(&g_hud_level, 0.0f);
            NSString *obsPath = @"/Applications/Obsidian.app";
            BOOL hasObs = [NSFileManager.defaultManager fileExistsAtPath:obsPath];
            NSString *iconPath = hasObs ? obsPath : @"/System/Library/CoreServices/Finder.app";
            NSString *title = hasObs ? @"Obsidian" : @"Finder";
            NSImage *icon = [NSWorkspace.sharedWorkspace iconForFile:iconPath];
            [self showSnapTitle:title secondary:@"" icon:icon];
        });
    });
}

@end

// C HUD entry points
void sm_hud_set_style(int32_t rim_mat, float r, float g, float b, float glow_gain, int32_t hud_pos) {
    float cr = sm_clamp01(r, 0.16f);
    float cg = sm_clamp01(g, 0.86f);
    float cb = sm_clamp01(b, 0.62f);
    float gg = isfinite(glow_gain) ? glow_gain : 1.0f;
    if (gg < 0.4f) gg = 0.4f;
    if (gg > 2.0f) gg = 2.0f;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        g_hud.rimMat = rim_mat;
        g_hud.customR = cr;
        g_hud.customG = cg;
        g_hud.customB = cb;
        g_hud.glowGain = gg;
        g_hud.hudPos = (hud_pos == 1) ? 1 : 0;
        [g_hud repositionForPointer];
    });
}

void sm_hud_arm_listen(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        [g_hud armListen];
    });
}

void sm_hud_update_partial(const uint8_t *primary, size_t plen,
                           const uint8_t *secondary, size_t slen) {
    NSString *p = (primary && plen) ? [[NSString alloc] initWithBytes:primary length:plen encoding:NSUTF8StringEncoding] : @"";
    NSString *s = (secondary && slen) ? [[NSString alloc] initWithBytes:secondary length:slen encoding:NSUTF8StringEncoding] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        [g_hud updatePrimary:(p ?: @"") secondary:(s ?: @"")];
    });
}

void sm_hud_snap(const uint8_t *title, size_t tlen,
                 const uint8_t *secondary, size_t slen,
                 const uint8_t *icon_path, size_t ilen,
                 int32_t pid) {
    NSString *t = (title && tlen) ? [[NSString alloc] initWithBytes:title length:tlen encoding:NSUTF8StringEncoding] : @"";
    NSString *s = (secondary && slen) ? [[NSString alloc] initWithBytes:secondary length:slen encoding:NSUTF8StringEncoding] : @"";
    NSString *ip = (icon_path && ilen) ? [[NSString alloc] initWithBytes:icon_path length:ilen encoding:NSUTF8StringEncoding] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        NSImage *icon = nil;
        if (pid > 0) {
            icon = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].icon;
        }
        if (!icon && ip.length > 0) {
            icon = [NSWorkspace.sharedWorkspace iconForFile:ip];
        }
        if (!icon) {
            icon = [NSImage imageWithSystemSymbolName:@"app.fill" accessibilityDescription:nil];
        }
        [g_hud showSnapTitle:(t ?: @"") secondary:(s ?: @"") icon:icon];
    });
}

void sm_hud_no_match(const uint8_t *heard, size_t hlen) {
    NSString *h = (heard && hlen) ? [[NSString alloc] initWithBytes:heard length:hlen encoding:NSUTF8StringEncoding] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        [g_hud showNoMatchHeard:(h ?: @"")];
    });
}

void sm_hud_cancel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        [g_hud cancelHide];
    });
}

void sm_hud_preview(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud) return;
        [g_hud runPreview];
    });
}

// -----------------------------------------------------------------------------
// Warm Audio Capture + Background Sherpa-ONNX Decoding Queue
// -----------------------------------------------------------------------------
static AVAudioEngine *g_audio_engine = nil;
static AVAudioConverter *g_converter = nil;
static AVAudioFormat *g_target_fmt = nil;
static double g_input_rate = 0.0;
static BOOL g_audio_running = NO;

#define RING_CAP 2400
static pthread_mutex_t g_audio_mu = PTHREAD_MUTEX_INITIALIZER;
static float g_ring[RING_CAP];
static int g_ring_w = 0;
static int g_ring_count = 0;
static BOOL g_streaming = NO;
static uint64_t g_asr_gen = 0;

static dispatch_queue_t g_asr_q = nil;
static _Atomic(uint64_t) g_asr_rec = 0;
static _Atomic(BOOL) g_warm_mic = YES;
static uint64_t g_asr_stream = 0;
static uint64_t g_asr_stream_gen = 0;
static char g_last_partial[512];

static void handle_audio_buffer(AVAudioPCMBuffer *buffer) {
    if (!g_converter || !g_target_fmt) return;
    double ratio = 16000.0 / (g_input_rate > 1.0 ? g_input_rate : 48000.0);
    AVAudioFrameCount outCap = (AVAudioFrameCount)((double)buffer.frameLength * ratio + 32.0);
    AVAudioPCMBuffer *outBuf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:g_target_fmt frameCapacity:outCap];
    if (!outBuf) return;

    __block BOOL supplied = NO;
    NSError *err = nil;
    [g_converter convertToBuffer:outBuf error:&err withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus *outStatus) {
        (void)inNumberOfPackets;
        if (supplied) {
            *outStatus = AVAudioConverterInputStatus_NoDataNow;
            return nil;
        }
        supplied = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return buffer;
    }];
    if (err || outBuf.frameLength == 0 || !outBuf.floatChannelData) return;

    float *ch = outBuf.floatChannelData[0];
    int count = (int)outBuf.frameLength;
    BOOL emit = NO;
    uint64_t gen = 0;
    float *chunkCopy = NULL;

    pthread_mutex_lock(&g_audio_mu);
    for (int i = 0; i < count; i++) {
        g_ring[g_ring_w] = ch[i];
        g_ring_w = (g_ring_w + 1) % RING_CAP;
        if (g_ring_count < RING_CAP) g_ring_count++;
    }
    if (g_streaming && atomic_load(&g_asr_rec) != 0) {
        emit = YES;
        gen = g_asr_gen;
        chunkCopy = (float *)malloc(sizeof(float) * (size_t)count);
        if (chunkCopy) memcpy(chunkCopy, ch, sizeof(float) * (size_t)count);
    }
    pthread_mutex_unlock(&g_audio_mu);

    if (emit && chunkCopy) {
        float sumSq = 0.0f;
        for (int i = 0; i < count; i++) sumSq += chunkCopy[i] * chunkCopy[i];
        float rms = sqrtf(sumSq / (float)(count > 0 ? count : 1));
        float lvl = powf(rms * 9.0f, 0.65f);
        if (lvl > 1.0f) lvl = 1.0f;
        if (g_hud) [g_hud setLevel:lvl];

        dispatch_async(g_asr_q, ^{
            uint64_t rec = atomic_load(&g_asr_rec);
            if (g_asr_stream_gen == gen && g_asr_stream != 0 && rec != 0) {
                uint8_t txt[512];
                double dec_ms = 0.0;
                int32_t n = sm_asr_feed(rec, g_asr_stream, chunkCopy, (size_t)count, txt, sizeof(txt) - 1, &dec_ms);
                if (n > 0) {
                    txt[n] = '\0';
                    if (strcmp((const char *)txt, g_last_partial) != 0) {
                        size_t cn = sm_utf8_safe_len((const char *)txt, sizeof(g_last_partial) - 1);
                        if (cn > 0) memcpy(g_last_partial, txt, cn);
                        g_last_partial[cn] = '\0';
                        push_event(SM_EV_ASR_PARTIAL, gen, (int32_t)llround(dec_ms * 10.0), (const char *)txt);
                    }
                }
            }
            free(chunkCopy);
        });
    }
}

static void stop_audio_if_running(void) {
    if (!g_audio_engine || !g_audio_running) return;
    [g_audio_engine.inputNode removeTapOnBus:0];
    [g_audio_engine stop];
    g_audio_running = NO;
    pthread_mutex_lock(&g_audio_mu);
    g_ring_w = 0;
    g_ring_count = 0;
    pthread_mutex_unlock(&g_audio_mu);
    sm_log_cstr("audio_stopped");
}

static BOOL start_audio_if_authorized(void) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) {
        return NO;
    }
    if (g_audio_running) return YES;
    if (!g_audio_engine) {
        g_audio_engine = [[AVAudioEngine alloc] init];
        g_target_fmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                        sampleRate:16000.0
                                                          channels:1
                                                       interleaved:NO];
    }
    AVAudioInputNode *input = g_audio_engine.inputNode;
    AVAudioFormat *hw = [input outputFormatForBus:0];
    if (hw.sampleRate <= 0 || hw.channelCount == 0) return NO;
    g_converter = [[AVAudioConverter alloc] initFromFormat:hw toFormat:g_target_fmt];
    g_input_rate = hw.sampleRate;
    [input removeTapOnBus:0];
    AVAudioFrameCount frames = (AVAudioFrameCount)(hw.sampleRate * 0.03);
    if (frames < 256) frames = 256;
    [input installTapOnBus:0 bufferSize:frames format:hw block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        (void)when;
        handle_audio_buffer(buffer);
    }];
    NSError *err = nil;
    [g_audio_engine prepare];
    if ([g_audio_engine startAndReturnError:&err]) {
        g_audio_running = YES;
        sm_log_fmt(@"audio_started sr=%.1f ch=%u", hw.sampleRate, hw.channelCount);
        return YES;
    }
    [input removeTapOnBus:0];
    sm_log_fmt(@"audio_start_err %@", err.localizedDescription ?: @"unknown");
    return NO;
}

void sm_host_set_warm_mic(int32_t enabled) {
    BOOL want = (enabled != 0);
    atomic_store(&g_warm_mic, want);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (want) {
            if (!g_audio_running) {
                start_audio_if_authorized();
                push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
            }
        } else {
            pthread_mutex_lock(&g_audio_mu);
            BOOL busy = g_streaming;
            pthread_mutex_unlock(&g_audio_mu);
            if (!busy && g_audio_running) {
                stop_audio_if_running();
                push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
            }
        }
    });
}

void sm_host_asr_begin(uint64_t gen) {
    if (!atomic_load(&g_warm_mic)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            start_audio_if_authorized();
        });
    }
    int take = 0;
    float *pre = NULL;
    pthread_mutex_lock(&g_audio_mu);
    take = g_ring_count < 1920 ? g_ring_count : 1920; // 120ms pre-roll
    if (take > 0) {
        pre = (float *)malloc(sizeof(float) * (size_t)take);
        if (pre) {
            int start = (g_ring_w - take + RING_CAP) % RING_CAP;
            for (int i = 0; i < take; i++) pre[i] = g_ring[(start + i) % RING_CAP];
        }
    }
    // Enqueue stream creation before flipping g_streaming so chunk 0 always
    // executes after stream creation on the serial g_asr_q.
    dispatch_async(g_asr_q, ^{
        if (g_asr_stream) {
            sm_asr_stream_free(g_asr_stream);
            g_asr_stream = 0;
        }
        g_last_partial[0] = '\0';
        g_asr_stream_gen = gen;
        uint64_t rec = atomic_load(&g_asr_rec);
        if (!rec) {
            if (pre) free(pre);
            return;
        }
        g_asr_stream = sm_asr_stream_new(rec);
        if (pre && take > 0 && g_asr_stream) {
            uint8_t txt[512];
            double dec_ms = 0.0;
            int32_t n = sm_asr_feed(rec, g_asr_stream, pre, (size_t)take, txt, sizeof(txt) - 1, &dec_ms);
            if (n > 0) {
                txt[n] = '\0';
                size_t cn = sm_utf8_safe_len((const char *)txt, sizeof(g_last_partial) - 1);
                if (cn > 0) memcpy(g_last_partial, txt, cn);
                g_last_partial[cn] = '\0';
                push_event(SM_EV_ASR_PARTIAL, gen, (int32_t)llround(dec_ms * 10.0), (const char *)txt);
            }
        }
        if (pre) free(pre);
    });
    g_asr_gen = gen;
    g_streaming = YES;
    pthread_mutex_unlock(&g_audio_mu);
}

void sm_host_asr_end_flush(uint64_t gen) {
    pthread_mutex_lock(&g_audio_mu);
    if (g_asr_gen == gen) g_streaming = NO;
    pthread_mutex_unlock(&g_audio_mu);
    if (g_hud) [g_hud setLevel:0.0f];

    if (!atomic_load(&g_warm_mic)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            stop_audio_if_running();
        });
    }

    dispatch_async(g_asr_q, ^{
        uint64_t rec = atomic_load(&g_asr_rec);
        if (g_asr_stream_gen != gen || g_asr_stream == 0 || rec == 0) {
            push_event(SM_EV_ASR_FINAL, gen, 0, "");
            return;
        }
        uint8_t txt[512];
        int32_t n = sm_asr_flush(rec, g_asr_stream, txt, sizeof(txt) - 1);
        txt[n > 0 ? n : 0] = '\0';
        sm_asr_stream_free(g_asr_stream);
        g_asr_stream = 0;
        g_asr_stream_gen = 0;
        push_event(SM_EV_ASR_FINAL, gen, 0, (const char *)txt);
    });
}

void sm_host_asr_cancel(uint64_t gen) {
    pthread_mutex_lock(&g_audio_mu);
    if (g_asr_gen == gen) g_streaming = NO;
    pthread_mutex_unlock(&g_audio_mu);
    if (g_hud) [g_hud setLevel:0.0f];

    if (!atomic_load(&g_warm_mic)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            stop_audio_if_running();
        });
    }

    dispatch_async(g_asr_q, ^{
        if (g_asr_stream_gen == gen && g_asr_stream != 0) {
            sm_asr_stream_free(g_asr_stream);
            g_asr_stream = 0;
            g_asr_stream_gen = 0;
        }
    });
}

// -----------------------------------------------------------------------------
// First-run Streaming Speech Model Downloader
// -----------------------------------------------------------------------------
static _Atomic(int32_t) g_model_status = SM_MODEL_MISSING;
static _Atomic(int32_t) g_model_progress = 0;

static BOOL model_files_present(void) {
    NSString *dir = sm_model_dir_ns();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *req = @[@"encoder.int8.onnx", @"decoder.int8.onnx", @"joiner.int8.onnx", @"tokens.txt"];
    for (NSString *fn in req) {
        if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:fn]]) return NO;
    }
    return YES;
}

static NSString *sha256_of_file(NSString *path) {
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    }
    fclose(f);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static void boot_asr_engine_async(void) {
    atomic_store(&g_model_status, SM_MODEL_LOADING);
    push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_LOADING, "Loading speech model...");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *dir = sm_model_dir_ns();
        const char *cdir = dir.fileSystemRepresentation;
        uint64_t rec = sm_asr_create((const uint8_t *)cdir, strlen(cdir));
        int32_t vocab = sm_asr_vocab_count((const uint8_t *)cdir, strlen(cdir));
        if (rec) {
            atomic_store(&g_model_status, SM_MODEL_READY);
            atomic_store(&g_model_progress, 100);
            dispatch_async(g_asr_q, ^{
                uint64_t old = atomic_exchange(&g_asr_rec, rec);
                if (old) sm_asr_destroy(old);
                sm_log_fmt(@"engine_ready vocab=%d", vocab);
                push_event(SM_EV_ENGINE_READY, 0, vocab, NULL);
                push_event(SM_EV_MODEL_STATE, 100, SM_MODEL_READY, "Ready");
            });
        } else {
            sm_log_cstr("engine_init_failed_removing_corrupt_model");
            [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
            atomic_store(&g_model_status, SM_MODEL_ERROR);
            push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Failed to load speech model. Retry to download.");
        }
    });
}

static NSString *find_file_recursive(NSString *root, NSString *filename) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        if ([rel.lastPathComponent isEqualToString:filename]) {
            return [root stringByAppendingPathComponent:rel];
        }
    }
    return nil;
}

@interface SMModelDownloader : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, assign) int32_t lastReportedPct;
@end

static SMModelDownloader *g_downloader = nil;

@implementation SMModelDownloader

- (void)start {
    int32_t st = atomic_load(&g_model_status);
    if (st == SM_MODEL_DOWNLOADING || st == SM_MODEL_LOADING) return;
    if (_session) {
        [_session invalidateAndCancel];
        _session = nil;
        _task = nil;
    }
    atomic_store(&g_model_status, SM_MODEL_DOWNLOADING);
    atomic_store(&g_model_progress, 0);
    _lastReportedPct = -1;
    push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_DOWNLOADING, "Downloading speech model...");
    sm_log_cstr("model_download_start");

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    NSURL *url = [NSURL URLWithString:kModelArchiveURL];
    _task = [_session downloadTaskWithURL:url];
    [_task resume];
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session; (void)downloadTask; (void)bytesWritten;
    if (totalBytesExpectedToWrite <= 0) return;
    int32_t pct = (int32_t)((totalBytesWritten * 100) / totalBytesExpectedToWrite);
    if (pct > 99) pct = 99;
    if (pct < 0) pct = 0;
    atomic_store(&g_model_progress, pct);
    if (_lastReportedPct < 0 || pct >= _lastReportedPct + 5) {
        _lastReportedPct = pct;
        push_event(SM_EV_MODEL_STATE, (uint64_t)pct, SM_MODEL_DOWNLOADING, "Downloading speech model...");
    }
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    NSHTTPURLResponse *http = [downloadTask.response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)downloadTask.response
        : nil;
    if (http && (http.statusCode < 200 || http.statusCode >= 300)) {
        sm_log_fmt(@"model_http_err status=%ld", (long)http.statusCode);
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Model server returned an error");
        [session finishTasksAndInvalidate];
        return;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = sm_data_dir_ns();
    NSString *tmpArchive = [base stringByAppendingPathComponent:@"model_download.tar.bz2"];
    NSString *tmpExtract = [base stringByAppendingPathComponent:@"model_extract_tmp"];
    NSString *stageDir = [base stringByAppendingPathComponent:@"model_stage_tmp"];
    [fm removeItemAtPath:tmpArchive error:nil];
    [fm removeItemAtPath:tmpExtract error:nil];
    [fm removeItemAtPath:stageDir error:nil];

    NSError *err = nil;
    if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:tmpArchive] error:&err]) {
        sm_log_fmt(@"model_move_err %@", err.localizedDescription ?: @"unknown");
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Could not save model archive");
        [session finishTasksAndInvalidate];
        return;
    }

    push_event(SM_EV_MODEL_STATE, 99, SM_MODEL_DOWNLOADING, "Verifying speech model...");
    NSString *gotSha = sha256_of_file(tmpArchive);
    if (!gotSha || ![gotSha isEqualToString:kModelArchiveSHA256]) {
        [fm removeItemAtPath:tmpArchive error:nil];
        sm_log_fmt(@"model_sha_mismatch got=%@ want=%@", gotSha ?: @"nil", kModelArchiveSHA256);
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Model checksum verification failed");
        [session finishTasksAndInvalidate];
        return;
    }

    push_event(SM_EV_MODEL_STATE, 99, SM_MODEL_DOWNLOADING, "Extracting speech model...");
    [fm createDirectoryAtPath:tmpExtract withIntermediateDirectories:YES attributes:nil error:nil];

    NSTask *tar = [[NSTask alloc] init];
    tar.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tar"];
    tar.arguments = @[@"-xjf", tmpArchive, @"-C", tmpExtract];
    BOOL launched = [tar launchAndReturnError:&err];
    if (!launched) {
        [fm removeItemAtPath:tmpArchive error:nil];
        [fm removeItemAtPath:tmpExtract error:nil];
        sm_log_fmt(@"model_tar_launch_err %@", err.localizedDescription ?: @"unknown");
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Could not launch tar extractor");
        [session finishTasksAndInvalidate];
        return;
    }
    [tar waitUntilExit];
    [fm removeItemAtPath:tmpArchive error:nil];

    if (tar.terminationStatus != 0) {
        [fm removeItemAtPath:tmpExtract error:nil];
        sm_log_fmt(@"model_extract_err status=%d", tar.terminationStatus);
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Could not extract speech model");
        [session finishTasksAndInvalidate];
        return;
    }

    [fm createDirectoryAtPath:stageDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSString *> *req = @[@"encoder.int8.onnx", @"decoder.int8.onnx", @"joiner.int8.onnx", @"tokens.txt"];
    BOOL ok = YES;
    for (NSString *fn in req) {
        NSString *src = find_file_recursive(tmpExtract, fn);
        if (!src) { ok = NO; break; }
        NSString *dst = [stageDir stringByAppendingPathComponent:fn];
        if (![fm moveItemAtPath:src toPath:dst error:nil]) { ok = NO; break; }
    }
    [fm removeItemAtPath:tmpExtract error:nil];

    if (!ok) {
        [fm removeItemAtPath:stageDir error:nil];
        sm_log_cstr("model_missing_files_after_extract");
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Downloaded model archive incomplete");
        [session finishTasksAndInvalidate];
        return;
    }

    NSString *dest = sm_model_dir_ns();
    [fm removeItemAtPath:dest error:nil];
    if (![fm moveItemAtPath:stageDir toPath:dest error:&err]) {
        [fm removeItemAtPath:stageDir error:nil];
        sm_log_fmt(@"model_swap_err %@", err.localizedDescription ?: @"unknown");
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, "Could not install speech model");
        [session finishTasksAndInvalidate];
        return;
    }

    [session finishTasksAndInvalidate];
    sm_log_cstr("model_download_complete_verified");
    boot_asr_engine_async();
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)task;
    if (error && atomic_load(&g_model_status) == SM_MODEL_DOWNLOADING) {
        sm_log_fmt(@"model_download_err %@", error.localizedDescription ?: @"unknown");
        atomic_store(&g_model_status, SM_MODEL_ERROR);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_ERROR, error.localizedDescription.UTF8String ?: "Download failed");
    }
    if (session == _session) {
        [_session finishTasksAndInvalidate];
        _session = nil;
        _task = nil;
    }
}

@end

int32_t sm_host_model_status(void) {
    return atomic_load(&g_model_status);
}

int32_t sm_host_model_progress(void) {
    return atomic_load(&g_model_progress);
}

void sm_host_start_model_download(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (model_files_present()) {
            boot_asr_engine_async();
            return;
        }
        if (!g_downloader) g_downloader = [[SMModelDownloader alloc] init];
        [g_downloader start];
    });
}

// -----------------------------------------------------------------------------
// Configurable CGEventTap (7 modifier presets + Custom key+mods, Hold / Double-tap, Capture)
// -----------------------------------------------------------------------------
static CFMachPortRef g_tap = NULL;
static CFRunLoopSourceRef g_tap_src = NULL;
static CFRunLoopRef g_tap_rl = NULL;
static dispatch_semaphore_t g_tap_exit_sem = nil;
static BOOL g_tap_active = NO;

static pthread_mutex_t g_hk_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_hk_kind = SM_KEY_LEFT_OPT;
static int32_t g_hk_keycode = -1;
static uint32_t g_hk_mods = 0; // Carbon/CG normalized mask: bit0=cmd, bit1=opt, bit2=ctrl, bit3=shift
static int32_t g_hk_mode = SM_MODE_HOLD;
static BOOL g_capturing = NO;

static BOOL g_trig_down = NO;
static BOOL g_trig_cancelled = NO;
static BOOL g_dtap_active = NO;
static uint64_t g_last_tap_up_ms = 0;
static uint64_t g_key_gen = 0;

static BOOL is_fn_keycode(int64_t kc) {
    switch (kc) {
        case 122: case 120: case 99: case 118:
        case 96: case 97: case 98: case 100:
        case 101: case 109: case 103: case 111:
        case 105: case 107: case 113: case 106:
            return YES;
        default:
            return NO;
    }
}

// IOKit NX device-dependent modifier masks
static const uint64_t kNxDevLShift = 0x00000002ULL;
static const uint64_t kNxDevRShift = 0x00000004ULL;
static const uint64_t kNxDevLCmd   = 0x00000008ULL;
static const uint64_t kNxDevRCmd   = 0x00000010ULL;
static const uint64_t kNxDevLCtrl  = 0x00000001ULL;
static const uint64_t kNxDevRCtrl  = 0x00002000ULL;
static const uint64_t kNxDevLAlt   = 0x00000020ULL;
static const uint64_t kNxDevRAlt   = 0x00000040ULL;

static uint32_t norm_mods(CGEventFlags f) {
    uint32_t m = 0;
    if (f & kCGEventFlagMaskCommand)   m |= 1u;
    if (f & kCGEventFlagMaskAlternate) m |= 2u;
    if (f & kCGEventFlagMaskControl)   m |= 4u;
    if (f & kCGEventFlagMaskShift)     m |= 8u;
    return m;
}

static NSString *keycode_name(int64_t kc) {
    switch (kc) {
        case 49: return @"Space";
        case 36: return @"Return";
        case 48: return @"Tab";
        case 53: return @"Esc";
        case 122: return @"F1"; case 120: return @"F2"; case 99: return @"F3"; case 118: return @"F4";
        case 96: return @"F5"; case 97: return @"F6"; case 98: return @"F7"; case 100: return @"F8";
        case 101: return @"F9"; case 109: return @"F10"; case 103: return @"F11"; case 111: return @"F12";
        case 105: return @"F13"; case 107: return @"F14"; case 113: return @"F15"; case 106: return @"F16";
        case 0: return @"A"; case 11: return @"B"; case 8: return @"C"; case 2: return @"D";
        case 14: return @"E"; case 3: return @"F"; case 5: return @"G"; case 4: return @"H";
        case 34: return @"I"; case 38: return @"J"; case 40: return @"K"; case 37: return @"L";
        case 46: return @"M"; case 45: return @"N"; case 31: return @"O"; case 35: return @"P";
        case 12: return @"Q"; case 15: return @"R"; case 1: return @"S"; case 17: return @"T";
        case 32: return @"U"; case 9: return @"V"; case 13: return @"W"; case 7: return @"X";
        case 16: return @"Y"; case 6: return @"Z";
        case 29: return @"0"; case 18: return @"1"; case 19: return @"2"; case 20: return @"3";
        case 21: return @"4"; case 23: return @"5"; case 22: return @"6"; case 26: return @"7";
        case 28: return @"8"; case 25: return @"9";
        case 50: return @"`"; case 27: return @"-"; case 24: return @"=";
        case 33: return @"["; case 30: return @"]"; case 42: return @"\\";
        case 41: return @";"; case 39: return @"'"; case 43: return @","; case 47: return @"."; case 44: return @"/";
        default: return [NSString stringWithFormat:@"Key%lld", kc];
    }
}

static NSString *format_custom_label(uint32_t mods, int64_t kc) {
    NSMutableString *s = [NSMutableString string];
    if (mods & 4u) [s appendString:@"⌃"];
    if (mods & 2u) [s appendString:@"⌥"];
    if (mods & 8u) [s appendString:@"⇧"];
    if (mods & 1u) [s appendString:@"⌘"];
    if (s.length > 0) [s appendString:@" "];
    [s appendString:keycode_name(kc)];
    return s;
}

static BOOL eval_mod_target(int32_t kind, CGEventFlags flags, int64_t keyCode, BOOL prevDown, BOOL *outOthers) {
    uint64_t raw = (uint64_t)flags;
    BOOL hasCmd = (flags & kCGEventFlagMaskCommand) != 0;
    BOOL hasAlt = (flags & kCGEventFlagMaskAlternate) != 0;
    BOOL hasCtrl = (flags & kCGEventFlagMaskControl) != 0;
    BOOL hasShift = (flags & kCGEventFlagMaskShift) != 0;
    BOOL hasFn = (flags & kCGEventFlagMaskSecondaryFn) != 0;
    BOOL lAlt = (raw & kNxDevLAlt) != 0, rAlt = (raw & kNxDevRAlt) != 0;
    BOOL lCmd = (raw & kNxDevLCmd) != 0, rCmd = (raw & kNxDevRCmd) != 0;
    BOOL lCtrl = (raw & kNxDevLCtrl) != 0, rCtrl = (raw & kNxDevRCtrl) != 0;
    BOOL lSh = (raw & kNxDevLShift) != 0, rSh = (raw & kNxDevRShift) != 0;
    (void)lSh; (void)rSh;

    BOOL down = NO, others = NO;
    switch (kind) {
        case SM_KEY_LEFT_OPT:
            if (!hasAlt) down = NO;
            else if (lAlt || rAlt) down = lAlt;
            else down = (keyCode == 58) ? YES : ((keyCode == 61) ? NO : prevDown);
            others = hasCmd || hasCtrl || hasShift || (hasAlt && rAlt);
            break;
        case SM_KEY_RIGHT_OPT:
            if (!hasAlt) down = NO;
            else if (lAlt || rAlt) down = rAlt;
            else down = (keyCode == 61) ? YES : ((keyCode == 58) ? NO : prevDown);
            others = hasCmd || hasCtrl || hasShift || (hasAlt && lAlt);
            break;
        case SM_KEY_LEFT_CMD:
            if (!hasCmd) down = NO;
            else if (lCmd || rCmd) down = lCmd;
            else down = (keyCode == 55) ? YES : ((keyCode == 54) ? NO : prevDown);
            others = hasAlt || hasCtrl || hasShift || (hasCmd && rCmd);
            break;
        case SM_KEY_RIGHT_CMD:
            if (!hasCmd) down = NO;
            else if (lCmd || rCmd) down = rCmd;
            else down = (keyCode == 54) ? YES : ((keyCode == 55) ? NO : prevDown);
            others = hasAlt || hasCtrl || hasShift || (hasCmd && lCmd);
            break;
        case SM_KEY_LEFT_CTRL:
            if (!hasCtrl) down = NO;
            else if (lCtrl || rCtrl) down = lCtrl;
            else down = (keyCode == 59) ? YES : ((keyCode == 62) ? NO : prevDown);
            others = hasCmd || hasAlt || hasShift || (hasCtrl && rCtrl);
            break;
        case SM_KEY_RIGHT_CTRL:
            if (!hasCtrl) down = NO;
            else if (lCtrl || rCtrl) down = rCtrl;
            else down = (keyCode == 62) ? YES : ((keyCode == 59) ? NO : prevDown);
            others = hasCmd || hasAlt || hasShift || (hasCtrl && lCtrl);
            break;
        case SM_KEY_FN:
            down = hasFn;
            others = hasCmd || hasAlt || hasCtrl || hasShift;
            break;
        default:
            break;
    }
    if (outOthers) *outOthers = others;
    return down;
}

static CGEventRef sm_event_tap_cb(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy; (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_tap && CFMachPortIsValid(g_tap)) CGEventTapEnable(g_tap, true);
        uint64_t cancelGen = 0;
        BOOL needCancel = NO;
        pthread_mutex_lock(&g_hk_mu);
        if (g_trig_down || g_dtap_active) {
            needCancel = YES;
            cancelGen = g_key_gen;
        }
        g_trig_down = NO;
        g_trig_cancelled = NO;
        g_dtap_active = NO;
        g_last_tap_up_ms = 0;
        pthread_mutex_unlock(&g_hk_mu);
        if (needCancel) push_event(SM_EV_TRIGGER_CANCEL, cancelGen, 0, NULL);
        return event;
    }

    pthread_mutex_lock(&g_hk_mu);
    BOOL capturing = g_capturing;
    int32_t hkKind = g_hk_kind;
    int32_t hkKc = g_hk_keycode;
    uint32_t hkMods = g_hk_mods;
    int32_t hkMode = g_hk_mode;
    pthread_mutex_unlock(&g_hk_mu);

    // Live shortcut recorder in Settings
    if (capturing) {
        if (type == kCGEventKeyDown) {
            int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            int64_t isRep = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat);
            if (isRep != 0) return NULL;
            if (kc == 53) { // Escape cancels capture
                pthread_mutex_lock(&g_hk_mu); g_capturing = NO; pthread_mutex_unlock(&g_hk_mu);
                push_event(SM_EV_KEY_CAPTURED, 0, -1, "");
                return NULL;
            }
            uint32_t mods = norm_mods(CGEventGetFlags(event));
            if (mods == 0 && !is_fn_keycode(kc)) {
                return NULL;
            }
            NSString *lbl = format_custom_label(mods, kc);
            pthread_mutex_lock(&g_hk_mu); g_capturing = NO; pthread_mutex_unlock(&g_hk_mu);
            int32_t packed = SM_KEY_CUSTOM | (((int32_t)kc & 0xFFFF) << 8);
            push_event(SM_EV_KEY_CAPTURED, (uint64_t)mods, packed, lbl.UTF8String);
            return NULL;
        }
        return event;
    }

    // Custom key+modifiers trigger
    if (hkKind == SM_KEY_CUSTOM && hkKc >= 0) {
        if (type == kCGEventKeyDown) {
            int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            int64_t isRep = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat);
            uint32_t mods = norm_mods(CGEventGetFlags(event));

            BOOL emitDown = NO, emitUp = NO, emitCancel = NO, swallow = NO;
            uint64_t gen = 0;

            pthread_mutex_lock(&g_hk_mu);
            if (kc == 53 && g_dtap_active) {
                g_dtap_active = NO;
                g_last_tap_up_ms = 0;
                emitCancel = YES;
                gen = g_key_gen;
                swallow = YES;
            } else if (kc == hkKc && mods == hkMods) {
                swallow = g_tap_active;
                if (isRep == 0) {
                    if (hkMode == SM_MODE_DOUBLE_TAP) {
                        if (g_dtap_active) {
                            g_dtap_active = NO;
                            g_last_tap_up_ms = 0;
                            emitUp = YES;
                            gen = g_key_gen;
                        } else {
                            uint64_t now = sm_uptime_ms();
                            if (g_last_tap_up_ms > 0 && (now - g_last_tap_up_ms) <= 320ULL) {
                                g_dtap_active = YES;
                                g_last_tap_up_ms = 0;
                                g_key_gen++;
                                emitDown = YES;
                                gen = g_key_gen;
                            } else {
                                g_trig_down = YES;
                                g_trig_cancelled = NO;
                            }
                        }
                    } else if (!g_trig_down) {
                        g_trig_down = YES;
                        g_trig_cancelled = NO;
                        g_key_gen++;
                        emitDown = YES;
                        gen = g_key_gen;
                    }
                }
            } else if (g_trig_down && !g_trig_cancelled) {
                g_trig_cancelled = YES;
                g_last_tap_up_ms = 0;
                if (hkMode == SM_MODE_HOLD) {
                    emitCancel = YES;
                    gen = g_key_gen;
                }
            }
            pthread_mutex_unlock(&g_hk_mu);

            if (emitCancel) push_event(SM_EV_TRIGGER_CANCEL, gen, 0, NULL);
            if (emitDown) push_event(SM_EV_TRIGGER_DOWN, gen, 0, NULL);
            if (emitUp) push_event(SM_EV_TRIGGER_UP, gen, 0, NULL);
            return swallow ? NULL : event;
        } else if (type == kCGEventKeyUp) {
            int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            if (kc == hkKc) {
                BOOL emitUp = NO, swallow = NO;
                uint64_t gen = 0;
                pthread_mutex_lock(&g_hk_mu);
                if (hkMode == SM_MODE_DOUBLE_TAP) {
                    if (g_trig_down) {
                        g_trig_down = NO;
                        if (!g_trig_cancelled && !g_dtap_active) {
                            g_last_tap_up_ms = sm_uptime_ms();
                        } else {
                            g_last_tap_up_ms = 0;
                        }
                        g_trig_cancelled = NO;
                    }
                } else if (g_trig_down) {
                    BOOL wasCancel = g_trig_cancelled;
                    g_trig_down = NO;
                    g_trig_cancelled = NO;
                    if (!wasCancel) {
                        emitUp = YES;
                        gen = g_key_gen;
                    }
                    swallow = g_tap_active;
                }
                pthread_mutex_unlock(&g_hk_mu);
                if (emitUp) push_event(SM_EV_TRIGGER_UP, gen, 0, NULL);
                return swallow ? NULL : event;
            }
        }
        return event;
    }

    // Modifier-key triggers
    if (type == kCGEventKeyDown) {
        int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        BOOL emitCancel = NO, swallow = NO;
        uint64_t gen = 0;
        pthread_mutex_lock(&g_hk_mu);
        if (kc == 53 && g_dtap_active) {
            g_dtap_active = NO;
            g_last_tap_up_ms = 0;
            emitCancel = YES;
            gen = g_key_gen;
            swallow = g_tap_active;
        } else if (g_trig_down && !g_trig_cancelled) {
            g_trig_cancelled = YES;
            g_last_tap_up_ms = 0;
            if (hkMode == SM_MODE_HOLD) {
                emitCancel = YES;
                gen = g_key_gen;
            }
        }
        pthread_mutex_unlock(&g_hk_mu);
        if (emitCancel) push_event(SM_EV_TRIGGER_CANCEL, gen, 0, NULL);
        return swallow ? NULL : event;
    }
    if (type == kCGEventFlagsChanged) {
        CGEventFlags flags = CGEventGetFlags(event);
        int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        BOOL emitDown = NO, emitUp = NO, emitCancel = NO;
        uint64_t gen = 0;

        pthread_mutex_lock(&g_hk_mu);
        BOOL others = NO;
        BOOL down = eval_mod_target(hkKind, flags, kc, g_trig_down, &others);

        if (hkMode == SM_MODE_DOUBLE_TAP) {
            if (down && !g_trig_down && !others) {
                g_trig_down = YES;
                g_trig_cancelled = NO;
                if (g_dtap_active) {
                    g_dtap_active = NO;
                    g_last_tap_up_ms = 0;
                    emitUp = YES;
                    gen = g_key_gen;
                } else {
                    uint64_t now = sm_uptime_ms();
                    if (g_last_tap_up_ms > 0 && (now - g_last_tap_up_ms) <= 320ULL) {
                        g_dtap_active = YES;
                        g_last_tap_up_ms = 0;
                        g_key_gen++;
                        emitDown = YES;
                        gen = g_key_gen;
                    }
                }
            } else if (down && g_trig_down && others) {
                g_trig_cancelled = YES;
                g_last_tap_up_ms = 0;
            } else if (!down && g_trig_down) {
                g_trig_down = NO;
                if (!g_trig_cancelled && !g_dtap_active) {
                    g_last_tap_up_ms = sm_uptime_ms();
                } else {
                    g_last_tap_up_ms = 0;
                }
                g_trig_cancelled = NO;
            }
        } else {
            // Hold mode
            if (down && !g_trig_down) {
                if (!others) {
                    g_trig_down = YES;
                    g_trig_cancelled = NO;
                    g_key_gen++;
                    emitDown = YES;
                    gen = g_key_gen;
                }
            } else if (down && g_trig_down) {
                if (others && !g_trig_cancelled) {
                    g_trig_cancelled = YES;
                    emitCancel = YES;
                    gen = g_key_gen;
                }
            } else if (!down && g_trig_down) {
                BOOL wasCancelled = g_trig_cancelled;
                g_trig_down = NO;
                g_trig_cancelled = NO;
                if (!wasCancelled) {
                    emitUp = YES;
                    gen = g_key_gen;
                }
            }
        }
        pthread_mutex_unlock(&g_hk_mu);

        if (emitCancel) push_event(SM_EV_TRIGGER_CANCEL, gen, 0, NULL);
        if (emitDown) push_event(SM_EV_TRIGGER_DOWN, gen, 0, NULL);
        if (emitUp) push_event(SM_EV_TRIGGER_UP, gen, 0, NULL);
    }
    return event;
}

void sm_host_session_done(uint64_t gen) {
    pthread_mutex_lock(&g_hk_mu);
    if (gen == 0 || g_key_gen == gen) {
        g_dtap_active = NO;
        g_last_tap_up_ms = 0;
    }
    pthread_mutex_unlock(&g_hk_mu);
}

void sm_host_set_hotkey(int32_t kind, int32_t keycode, uint32_t mods, int32_t mode) {
    BOOL needCancel = NO;
    uint64_t cancelGen = 0;
    pthread_mutex_lock(&g_hk_mu);
    if (g_trig_down || g_dtap_active) {
        needCancel = YES;
        cancelGen = g_key_gen;
    }
    g_hk_kind = kind;
    g_hk_keycode = keycode;
    g_hk_mods = mods;
    g_hk_mode = (mode == SM_MODE_DOUBLE_TAP) ? SM_MODE_DOUBLE_TAP : SM_MODE_HOLD;
    g_trig_down = NO;
    g_trig_cancelled = NO;
    g_dtap_active = NO;
    g_last_tap_up_ms = 0;
    pthread_mutex_unlock(&g_hk_mu);
    if (needCancel) push_event(SM_EV_TRIGGER_CANCEL, cancelGen, 0, NULL);
}

void sm_host_begin_key_capture(void) {
    BOOL needCancel = NO;
    uint64_t cancelGen = 0;
    pthread_mutex_lock(&g_hk_mu);
    if (g_trig_down || g_dtap_active) {
        needCancel = YES;
        cancelGen = g_key_gen;
    }
    g_capturing = YES;
    g_trig_down = NO;
    g_trig_cancelled = NO;
    g_dtap_active = NO;
    g_last_tap_up_ms = 0;
    pthread_mutex_unlock(&g_hk_mu);
    if (needCancel) push_event(SM_EV_TRIGGER_CANCEL, cancelGen, 0, NULL);
}

void sm_host_cancel_key_capture(void) {
    pthread_mutex_lock(&g_hk_mu);
    g_capturing = NO;
    pthread_mutex_unlock(&g_hk_mu);
}

static void stop_tap(void) {
    if (g_tap && CFMachPortIsValid(g_tap)) CGEventTapEnable(g_tap, false);
    if (g_tap_rl) CFRunLoopStop(g_tap_rl);
    if (g_tap_exit_sem) {
        dispatch_semaphore_wait(g_tap_exit_sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
        g_tap_exit_sem = nil;
    }
    if (g_tap_src) { CFRelease(g_tap_src); g_tap_src = NULL; }
    if (g_tap) { CFRelease(g_tap); g_tap = NULL; }
    g_tap_rl = NULL;
    g_tap_active = NO;
    pthread_mutex_lock(&g_hk_mu);
    g_trig_down = NO;
    g_trig_cancelled = NO;
    g_dtap_active = NO;
    g_last_tap_up_ms = 0;
    pthread_mutex_unlock(&g_hk_mu);
}

static BOOL start_tap(BOOL preferActive) {
    if (g_tap) return YES;
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) |
                       CGEventMaskBit(kCGEventKeyDown) |
                       CGEventMaskBit(kCGEventKeyUp);
    CFMachPortRef port = NULL;
    BOOL active = NO;
    if (preferActive) {
        port = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, sm_event_tap_cb, NULL);
        if (port) active = YES;
        else sm_log_cstr("hotkey_tap: default failed, fell back to listen_only");
    }
    if (!port) {
        port = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, mask, sm_event_tap_cb, NULL);
    }
    if (!port) return NO;

    g_tap = port;
    g_tap_active = active;
    g_tap_src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_semaphore_t exitSem = dispatch_semaphore_create(0);
    g_tap_exit_sem = exitSem;
    NSThread *t = [[NSThread alloc] initWithBlock:^{
        g_tap_rl = CFRunLoopGetCurrent();
        if (g_tap_src) CFRunLoopAddSource(g_tap_rl, g_tap_src, kCFRunLoopCommonModes);
        if (g_tap) CGEventTapEnable(g_tap, true);
        dispatch_semaphore_signal(sem);
        CFRunLoopRun();
        dispatch_semaphore_signal(exitSem);
    }];
    t.qualityOfService = NSQualityOfServiceUserInteractive;
    t.name = @"com.rhizomaticmonad.summon.keymonitor";
    [t start];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
    sm_log_fmt(@"hotkey_tap_started mode=%s", active ? "active" : "listen_only");
    return YES;
}

// -----------------------------------------------------------------------------
// Menu Bar Status Item (Monochrome template Summon glyph)
// -----------------------------------------------------------------------------
static NSImage *summon_menu_icon(BOOL ready) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect dst) {
        (void)dst;
        CGContextRef cg = NSGraphicsContext.currentContext.CGContext;
        CGPoint c = CGPointMake(9.0, 9.0);
        CGFloat alpha = ready ? 1.0 : 0.55;

        // Outer open portal arc
        CGContextSetLineWidth(cg, 1.85);
        CGContextSetLineCap(cg, kCGLineCapRound);
        CGContextSetRGBStrokeColor(cg, 0, 0, 0, alpha);
        CGContextAddArc(cg, c.x, c.y, 6.4, 0.58, M_PI * 2.0 - 0.14, 0);
        CGContextStrokePath(cg);

        // Snap dot in aperture
        CGContextSetRGBFillColor(cg, 0, 0, 0, alpha);
        CGFloat dx = c.x + cos(0.22) * 6.4;
        CGFloat dy = c.y + sin(0.22) * 6.4;
        CGContextFillEllipseInRect(cg, CGRectMake(dx - 1.15, dy - 1.15, 2.3, 2.3));

        if (ready) {
            // Crisp center 4-point spark
            CGFloat d = 3.1;
            CGFloat k = 0.95;
            CGMutablePathRef spark = CGPathCreateMutable();
            CGPathMoveToPoint(spark, NULL, c.x, c.y + d);
            CGPathAddQuadCurveToPoint(spark, NULL, c.x + k * 0.55, c.y + k * 0.55, c.x + d, c.y);
            CGPathAddQuadCurveToPoint(spark, NULL, c.x + k * 0.55, c.y - k * 0.55, c.x, c.y - d);
            CGPathAddQuadCurveToPoint(spark, NULL, c.x - k * 0.55, c.y - k * 0.55, c.x - d, c.y);
            CGPathAddQuadCurveToPoint(spark, NULL, c.x - k * 0.55, c.y + k * 0.55, c.x, c.y + d);
            CGPathCloseSubpath(spark);
            CGContextAddPath(cg, spark);
            CGContextFillPath(cg);
            CGPathRelease(spark);
        } else {
            // Hollow ring while setup needed
            CGContextSetLineWidth(cg, 1.35);
            CGContextAddEllipseInRect(cg, CGRectMake(c.x - 2.3, c.y - 2.3, 4.6, 4.6));
            CGContextStrokePath(cg);
        }
        return YES;
    }];
    img.template = YES;
    return img;
}

@interface SMMenuHandler : NSObject <NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *item;
@property (nonatomic, strong) NSMenuItem *statusEntry;
@property (nonatomic, assign) BOOL ready;
@property (nonatomic, assign) BOOL lastIconReady;
@property (nonatomic, assign) BOOL hasIconState;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, copy) NSString *lastMenuTitle;
@end

static SMMenuHandler *g_menu = nil;

@implementation SMMenuHandler

- (void)install {
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _statusText = @"Setup Needed";
    _item.button.image = summon_menu_icon(NO);
    _item.button.imagePosition = NSImageOnly;
    _item.button.toolTip = @"Summon";
    [_item.button setAccessibilityLabel:@"Summon"];

    NSMenu *m = [[NSMenu alloc] init];
    m.delegate = self;

    _statusEntry = [[NSMenuItem alloc] initWithTitle:@"Status: Setup Needed" action:nil keyEquivalent:@""];
    _statusEntry.enabled = NO;
    [m addItem:_statusEntry];
    [m addItem:[NSMenuItem separatorItem]];

    NSMenuItem *hist = [[NSMenuItem alloc] initWithTitle:@"History & Stats..." action:@selector(onHistory) keyEquivalent:@""];
    hist.target = self;
    [m addItem:hist];

    NSMenuItem *sett = [[NSMenuItem alloc] initWithTitle:@"Settings..." action:@selector(onSettings) keyEquivalent:@","];
    sett.target = self;
    [m addItem:sett];

    NSMenuItem *prev = [[NSMenuItem alloc] initWithTitle:@"Preview HUD" action:@selector(onPreview) keyEquivalent:@""];
    prev.target = self;
    [m addItem:prev];

    NSMenuItem *rel = [[NSMenuItem alloc] initWithTitle:@"Reload Apps & Windows" action:@selector(onReload) keyEquivalent:@""];
    rel.target = self;
    [m addItem:rel];

    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit Summon" action:@selector(onQuit) keyEquivalent:@"q"];
    quit.target = self;
    [m addItem:quit];

    _item.menu = m;
    [self syncMenu];
}

- (void)syncMenu {
    if (!_hasIconState || _lastIconReady != _ready) {
        _item.button.image = summon_menu_icon(_ready);
        _lastIconReady = _ready;
        _hasIconState = YES;
    }
    NSString *lbl = (_statusText.length > 0) ? _statusText : (_ready ? @"Ready" : @"Setup Needed");
    NSString *full = [NSString stringWithFormat:@"Status: %@", lbl];
    if (![_lastMenuTitle isEqualToString:full]) {
        _statusEntry.title = full;
        _lastMenuTitle = full;
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    sm_log_cstr("menu_opened");
    [self syncMenu];
}

- (void)onHistory {
    sm_log_cstr("menu_action history");
    push_event(SM_EV_MENU_HISTORY, 0, 0, NULL);
}

- (void)onSettings {
    sm_log_cstr("menu_action settings");
    push_event(SM_EV_MENU_SETTINGS, 0, 0, NULL);
}

- (void)onPreview {
    sm_log_cstr("menu_action preview_hud");
    push_event(SM_EV_MENU_PREVIEW, 0, 0, NULL);
}

- (void)onReload {
    sm_log_cstr("menu_action reload_targets");
    push_event(SM_EV_MENU_RELOAD, 0, 0, NULL);
}

- (void)onQuit {
    push_event(SM_EV_MENU_QUIT, 0, 0, NULL);
}

@end

// -----------------------------------------------------------------------------
// App/Window Scanner & AXUIElement Window Activator
// -----------------------------------------------------------------------------
static pthread_mutex_t g_win_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray *g_ax_windows = nil;
static NSArray *g_installed_cache = nil;
static CFAbsoluteTime g_installed_ts = 0;

static NSString *sanitize_tsv(NSString *s) {
    if (!s || s.length == 0) return @"";
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    out = [out stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    out = [out stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return out;
}

static NSArray *scan_installed_apps(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (g_installed_cache && (now - g_installed_ts) < 60.0) {
        return g_installed_cache;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *roots = @[
        @"/Applications",
        @"/Applications/Utilities",
        @"/System/Applications",
        @"/System/Applications/Utilities",
        [home stringByAppendingPathComponent:@"Applications"],
    ];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *root in roots) {
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *entry in entries) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *full = [root stringByAppendingPathComponent:entry];
            if ([entry.pathExtension.lowercaseString isEqualToString:@"app"]) {
                if (![seen containsObject:full]) {
                    [seen addObject:full];
                    [out addObject:@{ @"name": entry.stringByDeletingPathExtension, @"path": full }];
                }
            } else {
                BOOL isDir = NO;
                if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
                    for (NSString *sub in [fm contentsOfDirectoryAtPath:full error:nil]) {
                        if ([sub.pathExtension.lowercaseString isEqualToString:@"app"]) {
                            NSString *sp = [full stringByAppendingPathComponent:sub];
                            if (![seen containsObject:sp]) {
                                [seen addObject:sp];
                                [out addObject:@{ @"name": sub.stringByDeletingPathExtension, @"path": sp }];
                            }
                        }
                    }
                }
            }
        }
    }
    g_installed_cache = out;
    g_installed_ts = now;
    return out;
}

int32_t sm_host_scan_targets(uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
    @autoreleasepool {
        NSMutableString *tsv = [NSMutableString stringWithCapacity:4096];
        pid_t selfPid = getpid();
        NSMutableSet<NSString *> *runPaths = [NSMutableSet set];
        NSMutableSet<NSString *> *runNames = [NSMutableSet set];
        NSMutableArray *newAxWins = [NSMutableArray array];
        BOOL axOk = AXIsProcessTrusted();

        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.activationPolicy != NSApplicationActivationPolicyRegular || app.isTerminated || app.processIdentifier == selfPid) {
                continue;
            }
            NSString *path = app.bundleURL.path ?: @"";
            NSString *name = app.localizedName ?: path.lastPathComponent.stringByDeletingPathExtension ?: @"";
            if (name.length == 0) continue;
            if (path.length > 0) [runPaths addObject:path];
            [runNames addObject:name.lowercaseString];
            [tsv appendFormat:@"0\t%d\t-1\t0\t%@\t\t%@\n",
                app.processIdentifier, sanitize_tsv(name), sanitize_tsv(path)];

            if (axOk) {
                AXUIElementRef axApp = AXUIElementCreateApplication(app.processIdentifier);
                AXUIElementSetMessagingTimeout(axApp, 0.06f);
                CFTypeRef val = NULL;
                if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &val) == kAXErrorSuccess && val) {
                    if (CFGetTypeID(val) == CFArrayGetTypeID()) {
                        NSArray *wins = (__bridge NSArray *)val;
                        for (id wObj in wins) {
                            if (CFGetTypeID((__bridge CFTypeRef)wObj) != AXUIElementGetTypeID()) continue;
                            AXUIElementRef w = (__bridge AXUIElementRef)wObj;
                            AXUIElementSetMessagingTimeout(w, 0.06f);
                            CFTypeRef tRef = NULL;
                            NSString *title = @"";
                            if (AXUIElementCopyAttributeValue(w, kAXTitleAttribute, &tRef) == kAXErrorSuccess && tRef) {
                                if (CFGetTypeID(tRef) == CFStringGetTypeID()) {
                                    title = (__bridge_transfer NSString *)tRef;
                                } else {
                                    CFRelease(tRef);
                                }
                            }
                            if (title.length == 0) continue;
                            CFTypeRef mRef = NULL;
                            BOOL isMin = NO;
                            if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &mRef) == kAXErrorSuccess && mRef) {
                                CFTypeID tid = CFGetTypeID(mRef);
                                if (tid == CFBooleanGetTypeID()) {
                                    isMin = CFBooleanGetValue((CFBooleanRef)mRef) ? YES : NO;
                                } else if (tid == CFNumberGetTypeID()) {
                                    isMin = [(__bridge NSNumber *)mRef boolValue];
                                }
                                CFRelease(mRef);
                            }
                            NSInteger idx = (NSInteger)newAxWins.count;
                            [newAxWins addObject:wObj];
                            [tsv appendFormat:@"1\t%d\t%ld\t%d\t%@\t%@\t%@\n",
                                app.processIdentifier, (long)idx, isMin ? 1 : 0,
                                sanitize_tsv(name), sanitize_tsv(title), sanitize_tsv(path)];
                        }
                    }
                    CFRelease(val);
                }
                CFRelease(axApp);
            }
        }

        for (NSDictionary *item in scan_installed_apps()) {
            NSString *name = item[@"name"];
            NSString *path = item[@"path"];
            if ([runPaths containsObject:path] || [runNames containsObject:name.lowercaseString]) continue;
            [tsv appendFormat:@"2\t0\t-1\t0\t%@\t\t%@\n", sanitize_tsv(name), sanitize_tsv(path)];
        }

        pthread_mutex_lock(&g_win_mu);
        g_ax_windows = newAxWins;
        pthread_mutex_unlock(&g_win_mu);

        NSData *utf8 = [tsv dataUsingEncoding:NSUTF8StringEncoding];
        size_t n = utf8.length;
        if (n > cap) {
            const uint8_t *bytes = (const uint8_t *)utf8.bytes;
            size_t cut = cap;
            while (cut > 0 && bytes[cut - 1] != '\n') cut--;
            n = cut;
        }
        if (n > 0) memcpy(out, utf8.bytes, n);
        return (int32_t)n;
    }
}

static void open_url_async(NSURL *url) {
    if (!url) return;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    cfg.activates = YES;
    cfg.addsToRecentItems = NO;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *err) {
        (void)app;
        if (err) sm_log_fmt(@"open_err %@ %@", url.lastPathComponent, err.localizedDescription);
    }];
}

static void raise_ax_window(pid_t pid, AXUIElementRef specific, BOOL unmin) {
    if (!AXIsProcessTrusted()) return;
    if (specific) {
        if (CFGetTypeID(specific) != AXUIElementGetTypeID()) return;
        pid_t elPid = 0;
        if (AXUIElementGetPid(specific, &elPid) != kAXErrorSuccess || elPid != pid) return;
        AXUIElementSetMessagingTimeout(specific, 0.08f);
        if (unmin) AXUIElementSetAttributeValue(specific, kAXMinimizedAttribute, kCFBooleanFalse);
        AXUIElementSetAttributeValue(specific, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(specific, kAXRaiseAction);
        return;
    }
    AXUIElementRef axApp = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(axApp, 0.08f);
    CFTypeRef target = NULL;
    if (AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute, &target) != kAXErrorSuccess || !target || CFGetTypeID(target) != AXUIElementGetTypeID()) {
        if (target) { CFRelease(target); target = NULL; }
        CFTypeRef winsRef = NULL;
        if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &winsRef) == kAXErrorSuccess && winsRef) {
            if (CFGetTypeID(winsRef) == CFArrayGetTypeID()) {
                NSArray *arr = (__bridge NSArray *)winsRef;
                if (arr.count > 0 && CFGetTypeID((__bridge CFTypeRef)arr[0]) == AXUIElementGetTypeID()) {
                    target = CFRetain((__bridge CFTypeRef)arr[0]);
                }
            }
            CFRelease(winsRef);
        }
    }
    if (target) {
        AXUIElementRef w = (AXUIElementRef)target;
        AXUIElementSetMessagingTimeout(w, 0.08f);
        CFTypeRef mRef = NULL;
        if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &mRef) == kAXErrorSuccess && mRef) {
            BOOL isMin = NO;
            CFTypeID tid = CFGetTypeID(mRef);
            if (tid == CFBooleanGetTypeID()) isMin = CFBooleanGetValue((CFBooleanRef)mRef) ? YES : NO;
            else if (tid == CFNumberGetTypeID()) isMin = [(__bridge NSNumber *)mRef boolValue];
            if (isMin) {
                AXUIElementSetAttributeValue(w, kAXMinimizedAttribute, kCFBooleanFalse);
            }
            CFRelease(mRef);
        }
        AXUIElementSetAttributeValue(w, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(w, kAXRaiseAction);
        CFRelease(target);
    }
    CFRelease(axApp);
}

void sm_host_activate_target(int32_t kind, int32_t pid, int32_t win_idx,
                             const uint8_t *path_b, size_t path_len) {
    NSString *path = (path_b && path_len) ? [[NSString alloc] initWithBytes:path_b length:path_len encoding:NSUTF8StringEncoding] : @"";
    NSURL *url = path.length > 0 ? [NSURL fileURLWithPath:path] : nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (kind == SM_KIND_INSTALLED_APP) {
            open_url_async(url);
            return;
        }
        NSRunningApplication *app = pid > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid] : nil;
        if (!app || app.isTerminated) {
            open_url_async(url);
            return;
        }
        [app unhide];
        [app activateWithOptions:0];

        id axObj = nil;
        if (kind == SM_KIND_WINDOW && win_idx >= 0) {
            pthread_mutex_lock(&g_win_mu);
            if ((NSUInteger)win_idx < g_ax_windows.count) axObj = g_ax_windows[(NSUInteger)win_idx];
            pthread_mutex_unlock(&g_win_mu);
        }
        AXUIElementRef specific = axObj ? (__bridge AXUIElementRef)axObj : NULL;
        raise_ax_window(pid, specific, YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.025 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            AXUIElementRef sp = axObj ? (__bridge AXUIElementRef)axObj : NULL;
            raise_ax_window(pid, sp, NO);
        });
    });
}

// -----------------------------------------------------------------------------
// Permissions, Launch at Login, Lifecycle, & Window Promotion
// -----------------------------------------------------------------------------
int32_t sm_host_perm_flags(void) {
    int32_t f = 0;
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (st == AVAuthorizationStatusAuthorized) f |= SM_PERM_MIC_AUTH;
    else if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) f |= SM_PERM_MIC_DENIED;
    if (AXIsProcessTrusted()) f |= SM_PERM_AX;
    if (CGPreflightListenEventAccess()) f |= SM_PERM_LISTEN;
    if (g_audio_running) f |= SM_PERM_AUDIO_RUNNING;
    if (g_tap != NULL) f |= SM_PERM_TAP_RUNNING;
    if (g_tap_active) f |= SM_PERM_TAP_ACTIVE;
    return f;
}

void sm_host_request_mic(void) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
        return;
    }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
        sm_log_fmt(@"mic_prompt_result granted=%s", granted ? "true" : "false");
        push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
    }];
}

void sm_host_request_ax(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
    push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
}

void sm_host_reveal_app(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        if (![bundle hasSuffix:@".app"]) bundle = @"/Applications/Summon.app";
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:bundle]]];
    });
}

int32_t sm_host_get_launch_at_login(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:sm_launch_agent_path_ns()] ? 1 : 0;
}

void sm_host_set_launch_at_login(int32_t enabled) {
    NSString *path = sm_launch_agent_path_ns();
    if (!enabled) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        sm_log_cstr("launch_at_login=false");
        return;
    }
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    if (![bundlePath hasSuffix:@".app"] || !NSBundle.mainBundle.executablePath) {
        sm_log_cstr("launch_at_login=skipped_not_bundled");
        return;
    }
    NSString *execPath = NSBundle.mainBundle.executablePath;
    NSString *dir = path.stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *plist = @{
        @"Label": kLaunchAgentLabel,
        @"ProgramArguments": @[execPath],
        @"RunAtLoad": @YES,
        @"KeepAlive": @NO,
    };
    BOOL ok = [plist writeToFile:path atomically:YES];
    sm_log_fmt(@"launch_at_login=%s exec=%@", ok ? "true" : "write_failed", execPath);
}

void sm_host_ensure_armed(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL changed = NO;
        AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (st == AVAuthorizationStatusAuthorized && atomic_load(&g_warm_mic) && !g_audio_running) {
            start_audio_if_authorized();
            changed = YES;
        }
        BOOL ax = AXIsProcessTrusted();
        BOOL listen = CGPreflightListenEventAccess();
        if (g_tap && !CFMachPortIsValid(g_tap)) {
            sm_log_cstr("hotkey_tap_invalid_restarting");
            stop_tap();
            changed = YES;
        }
        if (!g_tap && (ax || listen)) {
            start_tap(ax);
            changed = YES;
        } else if (g_tap && ax && !g_tap_active) {
            stop_tap();
            start_tap(YES);
            changed = YES;
        } else if (g_tap && !ax && g_tap_active) {
            stop_tap();
            if (listen) start_tap(NO);
            changed = YES;
        }
        if (changed) {
            push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
        }
    });
}

void sm_host_set_status_ready(int32_t ready) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_menu) return;
        g_menu.ready = (ready != 0);
        [g_menu syncMenu];
    });
}

void sm_host_set_status_text(const uint8_t *msg, size_t len) {
    NSString *txt = (msg && len) ? [[NSString alloc] initWithBytes:msg length:len encoding:NSUTF8StringEncoding] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_menu) return;
        g_menu.statusText = txt ?: @"";
        [g_menu syncMenu];
    });
}

static BOOL g_want_dock = NO;

void sm_host_set_dock_visible(int32_t visible) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_want_dock = (visible != 0);
        if (!NSApp) return;
        NSApplicationActivationPolicy want = g_want_dock ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
        if (NSApp.activationPolicy != want) {
            [NSApp setActivationPolicy:want];
        }
    });
}

void sm_host_activate_front(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_want_dock = YES;
        if (!NSApp) return;
        if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular) {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        }
        void (^raiseOnce)(BOOL drop) = ^(BOOL drop) {
            for (NSWindow *w in NSApp.windows) {
                if (g_hud && w == g_hud.panel) continue;
                if ([w isKindOfClass:[NSPanel class]]) continue;
                if (![w.title isEqualToString:@"Summon"]) continue;
                w.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
                if (w.isMiniaturized) [w deminiaturize:nil];
                if (!drop) w.level = NSFloatingWindowLevel;
                [w orderFrontRegardless];
                [w makeKeyAndOrderFront:nil];
                if (drop) w.level = NSNormalWindowLevel;
            }
            [NSApp activate];
        };
        raiseOnce(NO);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            raiseOnce(NO);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            raiseOnce(NO);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (NSWindow *w in NSApp.windows) {
                if (g_hud && w == g_hud.panel) continue;
                if ([w isKindOfClass:[NSPanel class]]) continue;
                if (![w.title isEqualToString:@"Summon"]) continue;
                w.level = NSNormalWindowLevel;
            }
        });
    });
}

static id g_ws_obs1 = nil;
static id g_ws_obs2 = nil;
static id g_audio_obs = nil;

int32_t sm_host_init(void) {
    int fds[2];
    if (pipe(fds) == 0) {
        g_wake_r = fds[0];
        g_wake_w = fds[1];
        fcntl(g_wake_r, F_SETFL, O_NONBLOCK);
        fcntl(g_wake_w, F_SETFL, O_NONBLOCK);
    }

    g_asr_q = dispatch_queue_create("com.rhizomaticmonad.summon.asr", DISPATCH_QUEUE_SERIAL);

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApplication sharedApplication];
        NSApplicationActivationPolicy initPolicy = g_want_dock ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
        [NSApp setActivationPolicy:initPolicy];
        g_hud = [[SMHudController alloc] init];
        [g_hud prewarm];
        g_menu = [[SMMenuHandler alloc] init];
        [g_menu install];

        NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
        g_ws_obs1 = [nc addObserverForName:NSWorkspaceDidLaunchApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            (void)n;
            push_event(SM_EV_TARGETS_CHANGED, 0, 0, NULL);
        }];
        g_ws_obs2 = [nc addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            (void)n;
            push_event(SM_EV_TARGETS_CHANGED, 0, 0, NULL);
        }];
        g_audio_obs = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n;
            pthread_mutex_lock(&g_audio_mu);
            g_ring_w = 0;
            g_ring_count = 0;
            pthread_mutex_unlock(&g_audio_mu);
            if (g_audio_running) {
                [g_audio_engine.inputNode removeTapOnBus:0];
                [g_audio_engine stop];
                g_audio_running = NO;
            }
            if (atomic_load(&g_warm_mic)) {
                start_audio_if_authorized();
            }
            push_event(SM_EV_PERM_CHANGED, 0, 0, NULL);
        }];
        sm_host_ensure_armed();
    });

    if (model_files_present()) {
        boot_asr_engine_async();
    } else {
        atomic_store(&g_model_status, SM_MODEL_MISSING);
        push_event(SM_EV_MODEL_STATE, 0, SM_MODEL_MISSING, "Speech model needed");
        sm_host_start_model_download();
    }

    sm_log_fmt(@"summon_starting pid=%d version=0.3.0 backend=blood", getpid());
    return 1;
}

void sm_host_shutdown(void) {
    stop_tap();
    if (g_audio_engine) {
        [g_audio_engine.inputNode removeTapOnBus:0];
        [g_audio_engine stop];
        g_audio_running = NO;
    }
    if (g_asr_q) {
        dispatch_sync(g_asr_q, ^{
            if (g_asr_stream) { sm_asr_stream_free(g_asr_stream); g_asr_stream = 0; }
            uint64_t rec = atomic_exchange(&g_asr_rec, 0);
            if (rec) sm_asr_destroy(rec);
        });
    }
    if (g_wake_r >= 0) { close(g_wake_r); g_wake_r = -1; }
    if (g_wake_w >= 0) { close(g_wake_w); g_wake_w = -1; }
}
