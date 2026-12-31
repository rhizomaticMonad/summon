#include "sm_host.h"
#include "c-api.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  typedef HMODULE SmDlHandle;
  typedef INIT_ONCE SmOnce;
  #define SM_ONCE_INIT INIT_ONCE_STATIC_INIT
  static BOOL CALLBACK sm_once_tramp(PINIT_ONCE once, PVOID param, PVOID *ctx) {
      (void)once; (void)ctx;
      ((void (*)(void))param)();
      return TRUE;
  }
  static void sm_call_once(SmOnce *once, void (*fn)(void)) {
      InitOnceExecuteOnce(once, sm_once_tramp, (PVOID)fn, NULL);
  }
  static SmDlHandle sm_dl_open_utf8(const char *path) {
      wchar_t wp[2048];
      int n = MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, 2048);
      if (n <= 0) return NULL;
      return LoadLibraryExW(wp, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
  }
  static void *sm_dl_sym(SmDlHandle h, const char *sym) {
      return (void *)GetProcAddress(h, sym);
  }
  static int sm_exe_dir(char *buf, size_t cap) {
      wchar_t wp[2048];
      DWORD len = GetModuleFileNameW(NULL, wp, 2048);
      if (len == 0 || len >= 2048) return 0;
      int n = WideCharToMultiByte(CP_UTF8, 0, wp, (int)len, buf, (int)(cap - 1), NULL, NULL);
      if (n <= 0) return 0;
      buf[n] = '\0';
      char *s1 = strrchr(buf, '\\');
      char *s2 = strrchr(buf, '/');
      char *slash = s1 > s2 ? s1 : s2;
      if (!slash) return 0;
      *slash = '\0';
      return 1;
  }
  static FILE *sm_fopen_utf8(const char *path, const char *mode) {
      wchar_t wp[2048], wm[16];
      if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, 2048) <= 0) return NULL;
      if (MultiByteToWideChar(CP_UTF8, 0, mode, -1, wm, 16) <= 0) return NULL;
      return _wfopen(wp, wm);
  }
  static uint64_t now_ns(void) {
      static LARGE_INTEGER freq = {0};
      if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
      LARGE_INTEGER c;
      QueryPerformanceCounter(&c);
      return (uint64_t)((double)c.QuadPart * 1000000000.0 / (double)freq.QuadPart);
  }
#else
  #include <dlfcn.h>
  #include <pthread.h>
  #include <time.h>
  #include <unistd.h>
  #if defined(__APPLE__)
    #include <mach-o/dyld.h>
  #endif
  typedef void *SmDlHandle;
  typedef pthread_once_t SmOnce;
  #define SM_ONCE_INIT PTHREAD_ONCE_INIT
  static void sm_call_once(SmOnce *once, void (*fn)(void)) {
      pthread_once(once, fn);
  }
  static SmDlHandle sm_dl_open_utf8(const char *path) {
      return dlopen(path, RTLD_LAZY | RTLD_LOCAL);
  }
  static void *sm_dl_sym(SmDlHandle h, const char *sym) {
      return dlsym(h, sym);
  }
  static int sm_exe_dir(char *buf, size_t cap) {
  #if defined(__APPLE__)
      uint32_t bsz = (uint32_t)cap;
      if (_NSGetExecutablePath(buf, &bsz) != 0) return 0;
  #else
      ssize_t n = readlink("/proc/self/exe", buf, cap - 1);
      if (n <= 0) return 0;
      buf[n] = '\0';
  #endif
      char *slash = strrchr(buf, '/');
      if (!slash) return 0;
      *slash = '\0';
      return 1;
  }
  static FILE *sm_fopen_utf8(const char *path, const char *mode) {
      return fopen(path, mode);
  }
  static uint64_t now_ns(void) {
      struct timespec ts;
  #if defined(__APPLE__)
      clock_gettime(CLOCK_UPTIME_RAW, &ts);
  #else
      clock_gettime(CLOCK_MONOTONIC, &ts);
  #endif
      return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
  }
#endif

typedef struct SherpaApi {
    const SherpaOnnxOnlineRecognizer *(*create_rec)(const SherpaOnnxOnlineRecognizerConfig *);
    void (*destroy_rec)(const SherpaOnnxOnlineRecognizer *);
    const SherpaOnnxOnlineStream *(*create_stream)(const SherpaOnnxOnlineRecognizer *);
    void (*destroy_stream)(const SherpaOnnxOnlineStream *);
    void (*accept_wave)(const SherpaOnnxOnlineStream *, int32_t, const float *, int32_t);
    void (*input_finished)(const SherpaOnnxOnlineStream *);
    int32_t (*is_ready)(const SherpaOnnxOnlineRecognizer *, const SherpaOnnxOnlineStream *);
    void (*decode)(const SherpaOnnxOnlineRecognizer *, const SherpaOnnxOnlineStream *);
    const SherpaOnnxOnlineRecognizerResult *(*get_result)(const SherpaOnnxOnlineRecognizer *, const SherpaOnnxOnlineStream *);
    void (*destroy_result)(const SherpaOnnxOnlineRecognizerResult *);
} SherpaApi;

static SmOnce g_sherpa_once = SM_ONCE_INIT;
static SmDlHandle g_sherpa_dl = NULL;
static SherpaApi g_api;
static int g_api_ok = 0;

static void load_sherpa_once(void) {
    char exe_dir[2048];
    exe_dir[0] = '\0';
    int has_dir = sm_exe_dir(exe_dir, sizeof(exe_dir));

#if defined(__APPLE__)
    if (has_dir) {
        char cand[2200];
        snprintf(cand, sizeof(cand), "%s/../Frameworks/libsherpa-onnx-c-api.dylib", exe_dir);
        g_sherpa_dl = sm_dl_open_utf8(cand);
    }
    if (!g_sherpa_dl) {
        const char *home = getenv("HOME");
        if (home && home[0] != '\0') {
            char cand[2200];
            snprintf(cand, sizeof(cand), "%s/.local/share/summon/sherpa-onnx/lib/libsherpa-onnx-c-api.dylib", home);
            g_sherpa_dl = sm_dl_open_utf8(cand);
        }
    }
    if (!g_sherpa_dl) {
        g_sherpa_dl = sm_dl_open_utf8("vendor/lib/libsherpa-onnx-c-api.dylib");
    }
#elif defined(_WIN32)
    if (has_dir) {
        char cand[2200];
        snprintf(cand, sizeof(cand), "%s/sherpa-onnx-c-api.dll", exe_dir);
        g_sherpa_dl = sm_dl_open_utf8(cand);
    }
    if (!g_sherpa_dl) {
        const char *local = getenv("LOCALAPPDATA");
        if (local && local[0] != '\0') {
            char cand[2200];
            snprintf(cand, sizeof(cand), "%s/Summon/sherpa-onnx/lib/sherpa-onnx-c-api.dll", local);
            g_sherpa_dl = sm_dl_open_utf8(cand);
        }
    }
    if (!g_sherpa_dl) {
        g_sherpa_dl = sm_dl_open_utf8("vendor/lib/sherpa-onnx-c-api.dll");
    }
#else
    if (has_dir) {
        char cand[2200];
        snprintf(cand, sizeof(cand), "%s/../lib/libsherpa-onnx-c-api.so", exe_dir);
        g_sherpa_dl = sm_dl_open_utf8(cand);
        if (!g_sherpa_dl) {
            snprintf(cand, sizeof(cand), "%s/libsherpa-onnx-c-api.so", exe_dir);
            g_sherpa_dl = sm_dl_open_utf8(cand);
        }
    }
    if (!g_sherpa_dl) {
        const char *xdg = getenv("XDG_DATA_HOME");
        const char *home = getenv("HOME");
        char cand[2200];
        if (xdg && xdg[0] != '\0') {
            snprintf(cand, sizeof(cand), "%s/summon/sherpa-onnx/lib/libsherpa-onnx-c-api.so", xdg);
            g_sherpa_dl = sm_dl_open_utf8(cand);
        } else if (home && home[0] != '\0') {
            snprintf(cand, sizeof(cand), "%s/.local/share/summon/sherpa-onnx/lib/libsherpa-onnx-c-api.so", home);
            g_sherpa_dl = sm_dl_open_utf8(cand);
        }
    }
    if (!g_sherpa_dl) {
        g_sherpa_dl = sm_dl_open_utf8("libsherpa-onnx-c-api.so");
    }
#endif
    if (!g_sherpa_dl) return;

#define LOAD(field, sym) \
    g_api.field = sm_dl_sym(g_sherpa_dl, sym); \
    if (!g_api.field) return;

    LOAD(create_rec, "SherpaOnnxCreateOnlineRecognizer");
    LOAD(destroy_rec, "SherpaOnnxDestroyOnlineRecognizer");
    LOAD(create_stream, "SherpaOnnxCreateOnlineStream");
    LOAD(destroy_stream, "SherpaOnnxDestroyOnlineStream");
    LOAD(accept_wave, "SherpaOnnxOnlineStreamAcceptWaveform");
    LOAD(input_finished, "SherpaOnnxOnlineStreamInputFinished");
    LOAD(is_ready, "SherpaOnnxIsOnlineStreamReady");
    LOAD(decode, "SherpaOnnxDecodeOnlineStream");
    LOAD(get_result, "SherpaOnnxGetOnlineStreamResult");
    LOAD(destroy_result, "SherpaOnnxDestroyOnlineRecognizerResult");
#undef LOAD
    g_api_ok = 1;
}

static int ensure_sherpa(void) {
    sm_call_once(&g_sherpa_once, load_sherpa_once);
    return g_api_ok;
}

static size_t utf8_safe_prefix(const char *src, size_t len, size_t cap) {
    if (len <= cap) return len;
    size_t cut = cap;
    while (cut > 0 && ((unsigned char)src[cut] & 0xC0u) == 0x80u) {
        cut--;
    }
    return cut;
}

static size_t trim_copy_utf8(const char *src, uint8_t *dst, size_t cap) {
    if (!src || !dst || cap == 0) return 0;
    while (*src && isspace((unsigned char)*src)) src++;
    size_t len = strlen(src);
    while (len > 0 && isspace((unsigned char)src[len - 1])) len--;
    len = utf8_safe_prefix(src, len, cap);
    if (len > 0) memcpy(dst, src, len);
    return len;
}

static int file_exists(const char *path) {
    FILE *f = sm_fopen_utf8(path, "rb");
    if (!f) return 0;
    fclose(f);
    return 1;
}

int32_t sm_asr_vocab_count(const uint8_t *model_dir, size_t len) {
    if (!model_dir || len == 0 || len > 1000) return 0;
    char path[1088];
    memcpy(path, model_dir, len);
    path[len] = '\0';
    strncat(path, "/tokens.txt", sizeof(path) - len - 1);

    FILE *f = sm_fopen_utf8(path, "rb");
    if (!f) return 0;
    int32_t count = 0;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        char *sp = strchr(line, ' ');
        if (!sp) continue;
        *sp = '\0';
        if (strcmp(line, "<unk>") == 0 || strcmp(line, "<blk>") == 0 ||
            strcmp(line, "<eps>") == 0 || strcmp(line, "<blank>") == 0 ||
            line[0] == '\0') {
            continue;
        }
        count++;
    }
    fclose(f);
    return count;
}

uint64_t sm_asr_create(const uint8_t *model_dir, size_t len) {
    if (!ensure_sherpa()) return 0;
    if (!model_dir || len == 0 || len > 1000) return 0;
    char dir[1024];
    memcpy(dir, model_dir, len);
    dir[len] = '\0';

    char enc[1100], dec[1100], join[1100], tok[1100];
    snprintf(enc, sizeof(enc), "%s/encoder.int8.onnx", dir);
    snprintf(dec, sizeof(dec), "%s/decoder.int8.onnx", dir);
    snprintf(join, sizeof(join), "%s/joiner.int8.onnx", dir);
    snprintf(tok, sizeof(tok), "%s/tokens.txt", dir);

    if (!file_exists(enc) || !file_exists(dec) || !file_exists(join) || !file_exists(tok)) {
        return 0;
    }

    const char *decode_method = getenv("SUMMON_DECODE");
    if (!decode_method || decode_method[0] == '\0') decode_method = "greedy_search";

    SherpaOnnxOnlineRecognizerConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.feat_config.sample_rate = 16000;
    cfg.feat_config.feature_dim = 80;
    cfg.model_config.transducer.encoder = enc;
    cfg.model_config.transducer.decoder = dec;
    cfg.model_config.transducer.joiner = join;
    cfg.model_config.tokens = tok;
    cfg.model_config.num_threads = 4;
    cfg.model_config.provider = "cpu";
    cfg.model_config.modeling_unit = "cjkchar";
    cfg.model_config.debug = 0;
    cfg.decoding_method = decode_method;
    cfg.max_active_paths = 4;
    cfg.enable_endpoint = 0;
    cfg.hotwords_score = 1.0f;

    const SherpaOnnxOnlineRecognizer *rec = g_api.create_rec(&cfg);
    return (uint64_t)(uintptr_t)rec;
}

void sm_asr_destroy(uint64_t rec) {
    if (!rec || !ensure_sherpa()) return;
    g_api.destroy_rec((const SherpaOnnxOnlineRecognizer *)(uintptr_t)rec);
}

uint64_t sm_asr_stream_new(uint64_t rec) {
    if (!rec || !ensure_sherpa()) return 0;
    const SherpaOnnxOnlineStream *s =
        g_api.create_stream((const SherpaOnnxOnlineRecognizer *)(uintptr_t)rec);
    return (uint64_t)(uintptr_t)s;
}

void sm_asr_stream_free(uint64_t stream) {
    if (!stream || !ensure_sherpa()) return;
    g_api.destroy_stream((const SherpaOnnxOnlineStream *)(uintptr_t)stream);
}

int32_t sm_asr_feed(uint64_t rec_u, uint64_t stream_u, const float *samples, size_t count,
                    uint8_t *text_out, size_t text_cap, double *dec_ms_out) {
    if (!rec_u || !stream_u || !ensure_sherpa()) return 0;
    const SherpaOnnxOnlineRecognizer *rec = (const SherpaOnnxOnlineRecognizer *)(uintptr_t)rec_u;
    const SherpaOnnxOnlineStream *stream = (const SherpaOnnxOnlineStream *)(uintptr_t)stream_u;

    uint64_t t0 = now_ns();
    if (samples && count > 0) {
        g_api.accept_wave(stream, 16000, samples, (int32_t)count);
    }
    while (g_api.is_ready(rec, stream)) {
        g_api.decode(rec, stream);
    }
    const SherpaOnnxOnlineRecognizerResult *res = g_api.get_result(rec, stream);
    size_t written = 0;
    if (res) {
        if (res->text) written = trim_copy_utf8(res->text, text_out, text_cap);
        g_api.destroy_result(res);
    }
    if (dec_ms_out) {
        *dec_ms_out = (double)(now_ns() - t0) / 1000000.0;
    }
    return (int32_t)written;
}

int32_t sm_asr_flush(uint64_t rec_u, uint64_t stream_u, uint8_t *text_out, size_t text_cap) {
    if (!rec_u || !stream_u || !ensure_sherpa()) return 0;
    const SherpaOnnxOnlineRecognizer *rec = (const SherpaOnnxOnlineRecognizer *)(uintptr_t)rec_u;
    const SherpaOnnxOnlineStream *stream = (const SherpaOnnxOnlineStream *)(uintptr_t)stream_u;

    float zeros[6400];
    memset(zeros, 0, sizeof(zeros));
    g_api.accept_wave(stream, 16000, zeros, 6400);
    g_api.input_finished(stream);
    while (g_api.is_ready(rec, stream)) {
        g_api.decode(rec, stream);
    }
    const SherpaOnnxOnlineRecognizerResult *res = g_api.get_result(rec, stream);
    size_t written = 0;
    if (res) {
        if (res->text) written = trim_copy_utf8(res->text, text_out, text_cap);
        g_api.destroy_result(res);
    }
    return (int32_t)written;
}

static uint16_t rd_u16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

int32_t sm_wav_read_16k_mono(const uint8_t *path_b, size_t path_len, float *out, size_t max_samples) {
    if (!path_b || path_len == 0 || path_len > 2000 || !out || max_samples == 0) return -1;
    char path[2048];
    memcpy(path, path_b, path_len);
    path[path_len] = '\0';

    FILE *f = sm_fopen_utf8(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz < 44 || sz > 64 * 1024 * 1024) {
        fclose(f);
        return -1;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) {
        fclose(f);
        return -1;
    }
    size_t got = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    if (got < 44 || memcmp(buf, "RIFF", 4) != 0 || memcmp(buf + 8, "WAVE", 4) != 0) {
        free(buf);
        return -1;
    }

    size_t off = 12;
    uint16_t audio_fmt = 1, channels = 1, bits = 16;
    uint32_t sample_rate = 0;
    size_t data_start = 0, data_len = 0;
    while (off + 8 <= got) {
        uint32_t csize = rd_u32(buf + off + 4);
        size_t body = off + 8;
        if (memcmp(buf + off, "fmt ", 4) == 0 && csize >= 16 && body + 16 <= got) {
            audio_fmt = rd_u16(buf + body);
            channels = rd_u16(buf + body + 2);
            sample_rate = rd_u32(buf + body + 4);
            bits = rd_u16(buf + body + 14);
        } else if (memcmp(buf + off, "data", 4) == 0) {
            data_start = body;
            data_len = csize;
            if (body + data_len > got) data_len = got - body;
            break;
        }
        off = body + csize + (csize & 1u);
    }

    if (data_start == 0 || data_len == 0 || audio_fmt != 1 || bits != 16 || channels < 1 || sample_rate != 16000) {
        free(buf);
        return -1;
    }

    size_t frame_bytes = (size_t)channels * 2u;
    size_t frames = data_len / frame_bytes;
    if (frames > max_samples) frames = max_samples;
    for (size_t i = 0; i < frames; i++) {
        const uint8_t *p = buf + data_start + i * frame_bytes;
        float sum = 0.0f;
        for (uint16_t ch = 0; ch < channels; ch++) {
            int16_t raw = (int16_t)((uint16_t)p[ch * 2u] | ((uint16_t)p[ch * 2u + 1u] << 8));
            sum += (float)raw / 32768.0f;
        }
        out[i] = sum / (float)channels;
    }
    free(buf);
    return (int32_t)frames;
}
