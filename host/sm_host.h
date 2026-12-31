#ifndef SM_HOST_H
#define SM_HOST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Event types pushed from macOS host into Blood's event queue
enum {
    SM_EV_NONE            = 0,
    SM_EV_TRIGGER_DOWN    = 1,
    SM_EV_TRIGGER_UP      = 2,
    SM_EV_TRIGGER_CANCEL  = 3,
    SM_EV_ASR_PARTIAL     = 4,
    SM_EV_ASR_FINAL       = 5,
    SM_EV_MENU_HISTORY    = 6,
    SM_EV_MENU_SETTINGS   = 7,
    SM_EV_MENU_PREVIEW    = 8,
    SM_EV_MENU_RELOAD     = 9,
    SM_EV_MENU_QUIT       = 10,
    SM_EV_PERM_CHANGED    = 11,
    SM_EV_ENGINE_READY    = 12,
    SM_EV_TARGETS_CHANGED = 13,
    SM_EV_KEY_CAPTURED    = 14,
    SM_EV_MODEL_STATE     = 15,
};

// Permission bitmask returned by sm_host_perm_flags()
enum {
    SM_PERM_MIC_AUTH      = 1 << 0,
    SM_PERM_MIC_DENIED    = 1 << 1,
    SM_PERM_AX            = 1 << 2,
    SM_PERM_LISTEN        = 1 << 3,
    SM_PERM_AUDIO_RUNNING = 1 << 4,
    SM_PERM_TAP_RUNNING   = 1 << 5,
    SM_PERM_TAP_ACTIVE    = 1 << 6,
};

// Candidate kinds in target scan TSV and activation
enum {
    SM_KIND_RUNNING_APP   = 0,
    SM_KIND_WINDOW        = 1,
    SM_KIND_INSTALLED_APP = 2,
};

// Rim styles matching Blood Hex hex_hud.metal + Custom RGB rim
enum {
    SM_RIM_SANGUINE = 49,
    SM_RIM_PEARL    = 27,
    SM_RIM_PRISM    = 47,
    SM_RIM_CUSTOM   = 51,
};

// Hotkey kinds
enum {
    SM_KEY_LEFT_OPT   = 0,
    SM_KEY_RIGHT_OPT  = 1,
    SM_KEY_LEFT_CMD   = 2,
    SM_KEY_RIGHT_CMD  = 3,
    SM_KEY_LEFT_CTRL  = 4,
    SM_KEY_RIGHT_CTRL = 5,
    SM_KEY_FN         = 6,
    SM_KEY_CUSTOM     = 7,
};

// Hotkey activation modes
enum {
    SM_MODE_HOLD       = 0,
    SM_MODE_DOUBLE_TAP = 1,
};

// Model status codes
enum {
    SM_MODEL_ERROR       = -1,
    SM_MODEL_MISSING     = 0,
    SM_MODEL_DOWNLOADING = 1,
    SM_MODEL_READY       = 2,
    SM_MODEL_LOADING     = 3,
};

// Shared @repr(C) spring state stepped by Blood at 240Hz (96 bytes exact)
typedef struct SmHudSpring {
    float pill_w;
    float pill_w_vel;
    float target_w;
    float reveal;
    float reveal_vel;
    float target_reveal;
    float slide_y;
    float slide_y_vel;
    float target_slide_y;
    float dock_t;
    float voice;
    float pulse;
    float target_level;
    float phase;
    float sanguine_w;
    float target_sanguine;
    float sent_w;
    float target_sent;
    float sent_voice;
    float amber_w;
    float target_amber;
    int32_t rim_mat;
    int32_t active;
    int32_t pad0;
} SmHudSpring;

_Static_assert(sizeof(SmHudSpring) == 96, "SmHudSpring must be 96 bytes");

// Implemented in pure Blood (src/spring.blood) via @export("sm_hud_spring_step")
extern void sm_hud_spring_step(SmHudSpring *s, float dt);

// ---- Sherpa-ONNX portable C bridge (host/sherpa_bridge.c) ----
uint64_t sm_asr_create(const uint8_t *model_dir, size_t len);
void     sm_asr_destroy(uint64_t rec);
int32_t  sm_asr_vocab_count(const uint8_t *model_dir, size_t len);
uint64_t sm_asr_stream_new(uint64_t rec);
void     sm_asr_stream_free(uint64_t stream);
int32_t  sm_asr_feed(uint64_t rec, uint64_t stream, const float *samples, size_t count,
                     uint8_t *text_out, size_t text_cap, double *dec_ms_out);
int32_t  sm_asr_flush(uint64_t rec, uint64_t stream, uint8_t *text_out, size_t text_cap);
int32_t  sm_wav_read_16k_mono(const uint8_t *path, size_t len, float *out, size_t max_samples);

// ---- macOS host lifecycle, wakeup, logging, paths (host/mac_host.m) ----
int32_t  sm_host_init(void);
void     sm_host_shutdown(void);
int32_t  sm_host_wake_fd(void);
int32_t  sm_host_poll_event(int32_t *ev_kind, uint64_t *ev_gen, int32_t *ev_arg,
                            uint8_t *text_out, size_t text_cap);
void     sm_host_log(const uint8_t *msg, size_t len);
uint64_t sm_host_now_ms(void);
uint64_t sm_host_unix_sec(void);
int32_t  sm_host_data_dir(uint8_t *out, size_t cap);

// ---- Permissions, login item, & system actions ----
int32_t  sm_host_perm_flags(void);
void     sm_host_request_mic(void);
void     sm_host_request_ax(void);
void     sm_host_reveal_app(void);
void     sm_host_ensure_armed(void);
void     sm_host_set_dock_visible(int32_t visible);
void     sm_host_activate_front(void);
void     sm_host_set_status_ready(int32_t ready);
void     sm_host_set_status_text(const uint8_t *msg, size_t len);
int32_t  sm_host_get_launch_at_login(void);
void     sm_host_set_launch_at_login(int32_t enabled);
void     sm_host_set_warm_mic(int32_t enabled);
void     sm_host_session_done(uint64_t gen);

// ---- Configurable trigger hotkey & capture ----
void     sm_host_set_hotkey(int32_t kind, int32_t keycode, uint32_t mods, int32_t mode);
void     sm_host_begin_key_capture(void);
void     sm_host_cancel_key_capture(void);

// ---- First-run streaming speech model download ----
int32_t  sm_host_model_status(void);
int32_t  sm_host_model_progress(void);
void     sm_host_start_model_download(void);

// ---- App/window targets & activation ----
int32_t  sm_host_scan_targets(uint8_t *out, size_t cap);
void     sm_host_activate_target(int32_t kind, int32_t pid, int32_t win_idx,
                                 const uint8_t *path, size_t path_len);

// ---- Background ASR session control ----
void     sm_host_asr_begin(uint64_t gen);
void     sm_host_asr_end_flush(uint64_t gen);
void     sm_host_asr_cancel(uint64_t gen);

// ---- Fixed-canvas 588x120 120Hz Liquid Glass HUD ----
void     sm_hud_set_style(int32_t rim_mat, float r, float g, float b, float glow_gain, int32_t hud_pos);
void     sm_hud_arm_listen(void);
void     sm_hud_update_partial(const uint8_t *primary, size_t plen,
                               const uint8_t *secondary, size_t slen);
void     sm_hud_snap(const uint8_t *title, size_t tlen,
                     const uint8_t *secondary, size_t slen,
                     const uint8_t *icon_path, size_t ilen,
                     int32_t pid);
void     sm_hud_no_match(const uint8_t *heard, size_t hlen);
void     sm_hud_cancel(void);
void     sm_hud_preview(void);

#ifdef __cplusplus
}
#endif

#endif
