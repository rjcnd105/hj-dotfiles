// Ultra-low-memory (~1 MB PSS) native Android watcher daemon for fold-sync v3-nano.
//
// Responsibilities while idle (~1 MB PSS, 0 MB Java heap):
//   1. Subscribes to Android IClipboard via libbinder_ndk.so (dynamic tx code, 0-arg callback).
//   2. Watches /sdcard/DCIM/Screenshots via kernel inotify and streams new screenshots directly
//      over Tailscale raw binary TCP (zero Java startup, zero temp files).
//   3. Maintains authenticated (mutual HMAC-SHA256 challenge-response) raw binary TCP connection
//      to Mac Tailscale IP with 30s PING / 90s timeout and exponential reconnect backoff.
//   4. Spawns FoldClipBridge Java worker ONLY on demand when clipboard changes or Mac sends
//      SET_TEXT / SET_IMG, and lets it scale back to zero after 30s idle.
//
// Token is read from stdin (1 hex line) and wiped from memory/stack; never passed via argv.

#define _GNU_SOURCE
#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_TEXT_BYTES   (1u * 1024u * 1024u)
#define MAX_IMAGE_BYTES  (15u * 1024u * 1024u)
#define MAX_FRAME_BYTES  (MAX_IMAGE_BYTES + 256u)
#define HEARTBEAT_SEC    30
#define READ_TIMEOUT_SEC 90
#define WORKER_IDLE_SEC  30

// Wire frame types (TCP between fold-watch <-> fold-sync-mac, and local pipe <-> FoldClipBridge)
enum {
    MSG_AUTH_CHALLENGE = 0x01,
    MSG_AUTH_RESPONSE  = 0x02,
    MSG_AUTH_OK        = 0x03,
    MSG_PING           = 0x04,
    MSG_PONG           = 0x05,
    MSG_OTA_BRIDGE     = 0x07, // Mac -> Fold (authenticated): [hash8:8B][jar bytes]
    MSG_OTA_WATCH      = 0x08, // Mac -> Fold (authenticated): [hash8:8B][binary bytes]
    MSG_OTA_ACK        = 0x09, // Fold -> Mac: OTA applied
    MSG_FOLD_TEXT      = 0x10,
    MSG_FOLD_IMG       = 0x11, // payload: [src:1B (0=clip,1=shot)][raw image bytes]
    MSG_MAC_TEXT       = 0x20,
    MSG_MAC_IMG        = 0x21, // payload: [mimeLen:1B][mime][raw image bytes]
    MSG_ERR            = 0x30,
    // Internal watcher <-> Java worker pipe messages
    WMSG_READ_CLIP     = 0x40,
    WMSG_SET_TEXT      = 0x41,
    WMSG_SET_IMG       = 0x42,
    WMSG_NOOP          = 0x43,
};

// ---- Minimal self-contained SHA-256 & HMAC-SHA256 (zero external crypto deps) ----

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} sha256_ctx;

static const uint32_t K256[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

static inline uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32 - n)); }

static void sha256_transform(sha256_ctx *ctx, const uint8_t d[64]) {
    uint32_t m[64];
    for (int i = 0; i < 16; i++) {
        m[i] = ((uint32_t)d[i*4] << 24) | ((uint32_t)d[i*4+1] << 16) |
               ((uint32_t)d[i*4+2] << 8) | (uint32_t)d[i*4+3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(m[i-15], 7) ^ rotr32(m[i-15], 18) ^ (m[i-15] >> 3);
        uint32_t s1 = rotr32(m[i-2], 17) ^ rotr32(m[i-2], 19) ^ (m[i-2] >> 10);
        m[i] = m[i-16] + s0 + m[i-7] + s1;
    }
    uint32_t a=ctx->state[0], b=ctx->state[1], c=ctx->state[2], d0=ctx->state[3];
    uint32_t e=ctx->state[4], f=ctx->state[5], g=ctx->state[6], h=ctx->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + K256[i] + m[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d0 + t1;
        d0 = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0]+=a; ctx->state[1]+=b; ctx->state[2]+=c; ctx->state[3]+=d0;
    ctx->state[4]+=e; ctx->state[5]+=f; ctx->state[6]+=g; ctx->state[7]+=h;
}

static void sha256_init(sha256_ctx *ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0]=0x6a09e667; ctx->state[1]=0xbb67ae85; ctx->state[2]=0x3c6ef372; ctx->state[3]=0xa54ff53a;
    ctx->state[4]=0x510e527f; ctx->state[5]=0x9b05688c; ctx->state[6]=0x1f83d9ab; ctx->state[7]=0x5be0cd19;
}

static void sha256_update(sha256_ctx *ctx, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        ctx->data[ctx->datalen++] = data[i];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final(sha256_ctx *ctx, uint8_t hash[32]) {
    size_t i = ctx->datalen;
    ctx->data[i++] = 0x80;
    if (i > 56) {
        while (i < 64) ctx->data[i++] = 0;
        sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0;
    ctx->bitlen += (uint64_t)ctx->datalen * 8;
    for (int j = 0; j < 8; j++) ctx->data[63 - j] = (uint8_t)(ctx->bitlen >> (j * 8));
    sha256_transform(ctx, ctx->data);
    for (int j = 0; j < 8; j++) {
        hash[j*4]   = (uint8_t)(ctx->state[j] >> 24);
        hash[j*4+1] = (uint8_t)(ctx->state[j] >> 16);
        hash[j*4+2] = (uint8_t)(ctx->state[j] >> 8);
        hash[j*4+3] = (uint8_t)(ctx->state[j]);
    }
}

static void hmac_sha256(const uint8_t *key, size_t keylen,
                        const uint8_t *msg, size_t msglen, uint8_t out[32]) {
    uint8_t kpad[64];
    memset(kpad, 0, sizeof(kpad));
    if (keylen > 64) {
        sha256_ctx c; sha256_init(&c); sha256_update(&c, key, keylen); sha256_final(&c, kpad);
    } else {
        memcpy(kpad, key, keylen);
    }
    uint8_t ipad[64], opad[64];
    for (int i = 0; i < 64; i++) { ipad[i] = kpad[i] ^ 0x36; opad[i] = kpad[i] ^ 0x5c; }
    uint8_t inner[32];
    sha256_ctx c;
    sha256_init(&c); sha256_update(&c, ipad, 64); sha256_update(&c, msg, msglen); sha256_final(&c, inner);
    sha256_init(&c); sha256_update(&c, opad, 64); sha256_update(&c, inner, 32); sha256_final(&c, out);
    memset(kpad, 0, sizeof(kpad)); memset(ipad, 0, sizeof(ipad)); memset(opad, 0, sizeof(opad));
}

static bool ct_equal32(const uint8_t a[32], const uint8_t b[32]) {
    uint8_t diff = 0;
    for (int i = 0; i < 32; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

static int hex_decode(const char *hex, uint8_t *out, size_t max_out) {
    size_t len = strlen(hex);
    while (len > 0 && (hex[len-1] == '\n' || hex[len-1] == '\r' || hex[len-1] == ' ')) len--;
    if (len == 0 || (len % 2) != 0 || (len / 2) > max_out) return -1;
    for (size_t i = 0; i < len / 2; i++) {
        unsigned int v = 0;
        if (sscanf(hex + i * 2, "%2x", &v) != 1) return -1;
        out[i] = (uint8_t)v;
    }
    return (int)(len / 2);
}

// ---- Global runtime state ----

typedef AIBinder* (*fn_checkService)(const char* instance);
typedef void (*fn_startThreadPool)(void);

static volatile sig_atomic_t g_stop = 0;
static int g_clip_pipe[2] = {-1, -1};

static void on_signal(int sig) { (void)sig; g_stop = 1; }

static void* binder_onCreate(void* args) { return args; }
static void binder_onDestroy(void* ud) { (void)ud; }

static binder_status_t binder_dummy(AIBinder* b, transaction_code_t c,
                                    const AParcel* in, AParcel* out) {
    (void)b; (void)c; (void)in; (void)out;
    return STATUS_UNKNOWN_TRANSACTION;
}

static binder_status_t binder_onClipChanged(AIBinder* b, transaction_code_t code,
                                            const AParcel* in, AParcel* out) {
    (void)b; (void)in; (void)out;
    if (code == 1 && g_clip_pipe[1] >= 0) {
        uint8_t sig = 1;
        ssize_t ignored = write(g_clip_pipe[1], &sig, 1);
        (void)ignored;
    }
    return STATUS_OK;
}

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += (size_t)n;
    }
    return true;
}

static bool read_all_timeout(int fd, void *buf, size_t len, int timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    int64_t deadline = mono_ms() + timeout_ms;
    while (got < len) {
        if (g_stop) return false;
        int64_t rem = deadline - mono_ms();
        if (rem <= 0) return false;
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, (int)(rem > 5000 ? 5000 : rem));
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) continue;
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        got += (size_t)n;
    }
    return true;
}

static bool send_frame(int fd, uint8_t type, const void *payload, uint32_t len) {
    uint8_t hdr[5];
    hdr[0] = type;
    hdr[1] = (uint8_t)(len >> 24);
    hdr[2] = (uint8_t)(len >> 16);
    hdr[3] = (uint8_t)(len >> 8);
    hdr[4] = (uint8_t)(len);
    if (!write_all(fd, hdr, 5)) return false;
    if (len > 0 && payload != NULL) {
        if (!write_all(fd, payload, len)) return false;
    }
    return true;
}

static bool recv_frame(int fd, uint8_t *out_type, uint8_t **out_buf, uint32_t *out_len, int timeout_ms) {
    uint8_t hdr[5];
    if (!read_all_timeout(fd, hdr, 5, timeout_ms)) return false;
    uint8_t type = hdr[0];
    uint32_t len = ((uint32_t)hdr[1] << 24) | ((uint32_t)hdr[2] << 16) |
                   ((uint32_t)hdr[3] << 8) | (uint32_t)hdr[4];
    if (len > MAX_FRAME_BYTES) return false;
    uint8_t *buf = NULL;
    if (len > 0) {
        buf = (uint8_t *)malloc(len);
        if (!buf) return false;
        if (!read_all_timeout(fd, buf, len, timeout_ms)) {
            free(buf);
            return false;
        }
    }
    *out_type = type;
    *out_buf = buf;
    *out_len = len;
    return true;
}

static bool looks_like_image(const uint8_t *b, size_t len) {
    if (len < 12) return false;
    if (b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G') return true;
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return true;
    if (b[0] == 'G' && b[1] == 'I' && b[2] == 'F' && b[3] == '8') return true;
    if (b[0] == 'R' && b[1] == 'I' && b[2] == 'F' && b[3] == 'F' &&
        b[8] == 'W' && b[9] == 'E' && b[10] == 'B' && b[11] == 'P') return true;
    return false;
}

static bool ends_with_ci(const char *s, const char *suf) {
    size_t sl = strlen(s), fl = strlen(suf);
    if (sl < fl) return false;
    return strcasecmp(s + sl - fl, suf) == 0;
}

// ---- Scale-to-Zero on-demand Java worker management ----

typedef struct {
    pid_t pid;
    int to_worker;   // parent writes commands to worker stdin
    int from_worker; // parent reads responses from worker stdout
    const char *classpath;
    const char *last_uri_file;
} JavaWorker;

static void worker_close(JavaWorker *w) {
    if (w->to_worker >= 0) { close(w->to_worker); w->to_worker = -1; }
    if (w->from_worker >= 0) { close(w->from_worker); w->from_worker = -1; }
    if (w->pid > 0) {
        int status = 0;
        if (waitpid(w->pid, &status, WNOHANG) == 0) {
            kill(w->pid, SIGTERM);
            for (int i = 0; i < 10; i++) {
                if (waitpid(w->pid, &status, WNOHANG) != 0) break;
                usleep(50000);
            }
            if (waitpid(w->pid, &status, WNOHANG) == 0) {
                kill(w->pid, SIGKILL);
                waitpid(w->pid, &status, 0);
            }
        }
        w->pid = -1;
    }
}

static void worker_reap_if_exited(JavaWorker *w) {
    if (w->pid > 0) {
        int status = 0;
        if (waitpid(w->pid, &status, WNOHANG) > 0) {
            if (w->to_worker >= 0) { close(w->to_worker); w->to_worker = -1; }
            if (w->from_worker >= 0) { close(w->from_worker); w->from_worker = -1; }
            w->pid = -1;
        }
    }
}

static bool worker_ensure(JavaWorker *w) {
    worker_reap_if_exited(w);
    if (w->pid > 0 && w->to_worker >= 0 && w->from_worker >= 0) {
        return true;
    }

    int p_in[2], p_out[2];
    if (pipe2(p_in, O_CLOEXEC) != 0) return false;
    if (pipe2(p_out, O_CLOEXEC) != 0) { close(p_in[0]); close(p_in[1]); return false; }

    pid_t pid = fork();
    if (pid < 0) {
        close(p_in[0]); close(p_in[1]); close(p_out[0]); close(p_out[1]);
        return false;
    }
    if (pid == 0) {
        dup2(p_in[0], STDIN_FILENO);
        dup2(p_out[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) { dup2(devnull, STDERR_FILENO); close(devnull); }
        close(p_in[0]); close(p_in[1]); close(p_out[0]); close(p_out[1]);
        setenv("CLASSPATH", w->classpath, 1);
        char idle_str[16];
        snprintf(idle_str, sizeof(idle_str), "%d", WORKER_IDLE_SEC);
        execl("/system/bin/app_process", "app_process",
              "-Xms2m", "-Xmx64m", "/", "FoldClipBridge",
              "worker", w->last_uri_file, idle_str, (char *)NULL);
        _exit(127);
    }

    close(p_in[0]);
    close(p_out[1]);
    w->pid = pid;
    w->to_worker = p_in[1];
    w->from_worker = p_out[0];

    // Wait up to 8s for worker READY (WMSG_NOOP).
    uint8_t t = 0; uint8_t *b = NULL; uint32_t l = 0;
    if (!recv_frame(w->from_worker, &t, &b, &l, 8000)) {
        free(b);
        worker_close(w);
        return false;
    }
    free(b);
    return t == WMSG_NOOP;
}

// Forward a request to Java worker and read 1 reply frame; retries once if worker just scaled down.
static bool worker_call(JavaWorker *w, uint8_t req_type, const void *req_data, uint32_t req_len,
                        uint8_t *rep_type, uint8_t **rep_data, uint32_t *rep_len) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (!worker_ensure(w)) return false;
        if (send_frame(w->to_worker, req_type, req_data, req_len) &&
            recv_frame(w->from_worker, rep_type, rep_data, rep_len, 15000)) {
            return true;
        }
        worker_close(w);
    }
    return false;
}

// ---- TCP connection + mutual HMAC-SHA256 authentication ----

static int connect_and_auth(const char *ip, int port, const uint8_t token[32], const char *version_tag) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip, &addr.sin_addr) != 1) { close(fd); return -1; }

    // Non-blocking connect with 5s timeout
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (r < 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (r < 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, 5000);
        int soerr = 0; socklen_t slen = sizeof(soerr);
        if (pr <= 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) < 0 || soerr != 0) {
            close(fd);
            return -1;
        }
    }
    fcntl(fd, F_SETFL, flags);

    // 1. Receive 32B server challenge
    uint8_t t = 0; uint8_t *chal = NULL; uint32_t clen = 0;
    if (!recv_frame(fd, &t, &chal, &clen, 5000) || t != MSG_AUTH_CHALLENGE || clen != 32) {
        free(chal); close(fd); return -1;
    }

    // 2. Send 32B HMAC(token, server_nonce) || 32B client_nonce || version_tag
    size_t vlen = version_tag ? strlen(version_tag) : 0;
    if (vlen > 64) vlen = 64;
    uint8_t resp[128];
    hmac_sha256(token, 32, chal, 32, resp);
    free(chal);
    int urand = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (urand < 0 || read(urand, resp + 32, 32) != 32) {
        if (urand >= 0) close(urand);
        close(fd);
        return -1;
    }
    close(urand);
    if (vlen > 0) memcpy(resp + 64, version_tag, vlen);
    if (!send_frame(fd, MSG_AUTH_RESPONSE, resp, (uint32_t)(64 + vlen))) { close(fd); return -1; }

    // 3. Verify server mutual auth HMAC(token, client_nonce)
    uint8_t *srv_mac = NULL; uint32_t mlen = 0;
    if (!recv_frame(fd, &t, &srv_mac, &mlen, 5000) || t != MSG_AUTH_OK || mlen != 32) {
        free(srv_mac); close(fd); return -1;
    }
    uint8_t expected[32];
    hmac_sha256(token, 32, resp + 32, 32, expected);
    bool ok = ct_equal32(srv_mac, expected);
    free(srv_mac);
    if (!ok) { close(fd); return -1; }

    return fd;
}

// ---- Native screenshot streaming (zero Java startup!) ----

static uint8_t g_last_img_hash[32];
static int64_t g_last_img_at = 0;

static bool dedupe_image_bytes(const uint8_t *data, size_t len) {
    uint8_t h[32];
    sha256_ctx c; sha256_init(&c); sha256_update(&c, data, len); sha256_final(&c, h);
    int64_t now = mono_ms();
    if (ct_equal32(h, g_last_img_hash) && (now - g_last_img_at) < 5000) {
        return true; // duplicate
    }
    memcpy(g_last_img_hash, h, 32);
    g_last_img_at = now;
    return false;
}

static bool handle_screenshot_file(int sock, const char *dir, const char *name) {
    if (!name || name[0] == '\0' || name[0] == '.' || strncmp(name, "thumbnail_", 10) == 0) {
        return true;
    }
    if (!ends_with_ci(name, ".jpg") && !ends_with_ci(name, ".jpeg") &&
        !ends_with_ci(name, ".png") && !ends_with_ci(name, ".webp")) {
        return true;
    }
    char path[1024];
    int pn = snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (pn <= 0 || (size_t)pn >= sizeof(path)) return true;

    // Brief settle for Samsung SmartCapture rename/write completion.
    usleep(250000);

    int f = open(path, O_RDONLY | O_CLOEXEC);
    if (f < 0) return true;
    struct stat st;
    if (fstat(f, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 12 || (uint64_t)st.st_size > MAX_IMAGE_BYTES) {
        close(f);
        return true;
    }
    size_t sz = (size_t)st.st_size;
    uint8_t *payload = (uint8_t *)malloc(1 + sz);
    if (!payload) { close(f); return true; }
    payload[0] = 1; // source = shot

    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(f, payload + 1 + got, sz - got);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(f);

    bool ok = true;
    if (got == sz && looks_like_image(payload + 1, sz) && !dedupe_image_bytes(payload + 1, sz)) {
        ok = send_frame(sock, MSG_FOLD_IMG, payload, (uint32_t)(1 + sz));
    }
    free(payload);
    return ok;
}

static bool is_hex8(const char *s) {
    if (!s) return false;
    for (int i = 0; i < 8; i++) {
        char c = s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

static void hex_encode32(const uint8_t in[32], char out[65]) {
    static const char kHex[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        out[i * 2]     = kHex[(in[i] >> 4) & 0xf];
        out[i * 2 + 1] = kHex[in[i] & 0xf];
    }
    out[64] = '\0';
}

static bool atomic_write_file(const char *final_path, const uint8_t *data, size_t len, mode_t mode) {
    char tmp[600];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.%d", final_path, (int)getpid());
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return false;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd < 0) return false;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            return false;
        }
        off += (size_t)w;
    }
    if (fchmod(fd, mode) != 0) {
        close(fd);
        unlink(tmp);
        return false;
    }
    close(fd);
    if (rename(tmp, final_path) != 0) {
        unlink(tmp);
        return false;
    }
    return true;
}

static void cleanup_old_hashed_files(const char *prefix, const char *suffix, const char *keep_base) {
    DIR *d = opendir("/data/local/tmp");
    if (!d) return;
    size_t plen = strlen(prefix);
    size_t slen = strlen(suffix);
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        const char *name = de->d_name;
        size_t nlen = strlen(name);
        if (nlen != plen + 8 + slen) continue;
        if (strncmp(name, prefix, plen) != 0) continue;
        if (slen > 0 && strcmp(name + plen + 8, suffix) != 0) continue;
        if (!is_hex8(name + plen)) continue;
        if (keep_base && strcmp(name, keep_base) == 0) continue;
        char full[512];
        if (snprintf(full, sizeof(full), "/data/local/tmp/%s", name) < (int)sizeof(full)) {
            unlink(full);
        }
    }
    closedir(d);
}

static void write_meta_file(const char *watch_bin, const char *bridge_jar, const char *scrcpy_jar,
                            uint32_t tx_add, int tx_args, const char *ver_tag) {
    char content[2048];
    int n = snprintf(content, sizeof(content),
                     "WATCH_BIN='%s'\nBRIDGE_JAR='%s'\nSCRCPY_JAR='%s'\n"
                     "TX_ADD='%u'\nTX_ARGS='%d'\nVER_TAG='%s'\n",
                     watch_bin, bridge_jar, scrcpy_jar, tx_add, tx_args, ver_tag);
    if (n > 0 && (size_t)n < sizeof(content)) {
        atomic_write_file("/data/local/tmp/fold-watch.meta",
                          (const uint8_t *)content, (size_t)n, 0644);
    }
}

// ---- Main ----

int main(int argc, char **argv) {
    if (argc < 9) {
        fprintf(stderr, "Usage: fold-watch <mac_ip> <port> <shot_dir> <scrcpy_jar> <bridge_jar> <last_uri_file> <tx_add_listener> <tx_arg_count>\n");
        return 2;
    }

    const char *mac_ip = argv[1];
    int port = atoi(argv[2]);
    const char *shot_dir = argv[3];
    const char *scrcpy_jar = argv[4];
    const char *bridge_jar = argv[5];
    const char *last_uri_file = argv[6];
    uint32_t tx_add_listener = (uint32_t)atoi(argv[7]);
    int tx_arg_count = atoi(argv[8]);
    const char *version_tag = (argc >= 10 && strcmp(argv[9], "--daemon") != 0) ? argv[9] : "";
    bool daemon_mode = false;
    for (int i = 9; i < argc; i++) {
        if (strcmp(argv[i], "--daemon") == 0) daemon_mode = true;
    }

    // Read 64-hex-char (32-byte) shared secret from stdin and wipe immediately.
    char token_hex[128];
    if (!fgets(token_hex, sizeof(token_hex), stdin)) {
        fprintf(stderr, "missing token on stdin\n");
        return 2;
    }
    uint8_t token[32];
    if (hex_decode(token_hex, token, 32) != 32) {
        memset(token_hex, 0, sizeof(token_hex));
        fprintf(stderr, "invalid 32-byte hex token\n");
        return 2;
    }
    memset(token_hex, 0, sizeof(token_hex));

    // Detach cleanly into background daemon if --daemon is passed
    if (daemon_mode) {
        pid_t dpid = fork();
        if (dpid < 0) return 7;
        if (dpid > 0) {
            printf("STARTED %d\n", (int)dpid);
            fflush(stdout);
            return 0;
        }
        setsid();
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) {
            dup2(dn, STDIN_FILENO);
            dup2(dn, STDOUT_FILENO);
            dup2(dn, STDERR_FILENO);
            if (dn > 2) close(dn);
        }
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    // Ensure single instance via PID file
    FILE *pf = fopen("/data/local/tmp/fold-watch.pid", "r");
    if (pf) {
        int old_pid = 0;
        if (fscanf(pf, "%d", &old_pid) == 1 && old_pid > 1 && old_pid != (int)getpid()) {
            kill((pid_t)old_pid, SIGTERM);
            usleep(100000);
        }
        fclose(pf);
    }
    pf = fopen("/data/local/tmp/fold-watch.pid", "w");
    if (pf) {
        fprintf(pf, "%d\n", (int)getpid());
        fclose(pf);
    }

    // Self-pipe for binder callback -> main poll loop
    if (pipe2(g_clip_pipe, O_NONBLOCK | O_CLOEXEC) != 0) return 3;

    // Register native IClipboard listener via libbinder_ndk.so
    void *h = dlopen("libbinder_ndk.so", RTLD_NOW);
    if (!h) { fprintf(stderr, "dlopen libbinder_ndk.so failed\n"); return 4; }
    fn_checkService checkService = (fn_checkService)dlsym(h, "AServiceManager_checkService");
    fn_startThreadPool startPool = (fn_startThreadPool)dlsym(h, "ABinderProcess_startThreadPool");
    if (!checkService || !startPool) return 4;
    startPool();

    AIBinder *clipBinder = checkService("clipboard");
    if (!clipBinder) { fprintf(stderr, "clipboard service unavailable\n"); return 5; }
    AIBinder_Class *clipCls = AIBinder_Class_define("android.content.IClipboard", binder_onCreate, binder_onDestroy, binder_dummy);
    if (!AIBinder_associateClass(clipBinder, clipCls)) return 5;

    AIBinder_Class *listenerCls = AIBinder_Class_define(
        "android.content.IOnPrimaryClipChangedListener", binder_onCreate, binder_onDestroy, binder_onClipChanged);
    AIBinder *listener = AIBinder_new(listenerCls, NULL);
    if (!listener) return 5;

    AParcel *in = NULL, *out = NULL;
    if (AIBinder_prepareTransaction(clipBinder, &in) != STATUS_OK) return 6;
    AParcel_writeStrongBinder(in, listener);
    AParcel_writeString(in, "com.android.shell", strlen("com.android.shell"));
    AParcel_writeString(in, NULL, -1);
    AParcel_writeInt32(in, 0); // userId
    if (tx_arg_count >= 5) {
        AParcel_writeInt32(in, 0); // deviceId (Android 14+)
    }
    if (AIBinder_transact(clipBinder, tx_add_listener, &in, &out, 0) != STATUS_OK) return 6;
    AStatus *astatus = NULL;
    if (AParcel_readStatusHeader(out, &astatus) != STATUS_OK || !AStatus_isOk(astatus)) {
        if (astatus) AStatus_delete(astatus);
        AParcel_delete(out);
        return 6;
    }
    AStatus_delete(astatus);
    AParcel_delete(out);

    // Watch /sdcard/DCIM/Screenshots with kernel inotify
    int ino_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    int ino_wd = -1;
    if (ino_fd >= 0) {
        ino_wd = inotify_add_watch(ino_fd, shot_dir, IN_CLOSE_WRITE | IN_MOVED_TO);
        (void)ino_wd;
    }

    char cur_watch_bin[512];
    char cur_bridge_jar[512];
    char cur_ver_tag[64];
    snprintf(cur_watch_bin, sizeof(cur_watch_bin), "%s", argv[0]);
    snprintf(cur_bridge_jar, sizeof(cur_bridge_jar), "%s", bridge_jar);
    snprintf(cur_ver_tag, sizeof(cur_ver_tag), "%s", version_tag);

    write_meta_file(cur_watch_bin, cur_bridge_jar, scrcpy_jar, tx_add_listener, tx_arg_count, cur_ver_tag);

    char classpath[1024];
    snprintf(classpath, sizeof(classpath), "%s:%s", scrcpy_jar, cur_bridge_jar);
    JavaWorker worker = {
        .pid = -1, .to_worker = -1, .from_worker = -1,
        .classpath = classpath, .last_uri_file = last_uri_file
    };

    int backoff_sec = 1;
    int64_t suppress_clip_until = 0;

    while (!g_stop) {
        worker_reap_if_exited(&worker);

        int sock = connect_and_auth(mac_ip, port, token, cur_ver_tag);
        if (sock < 0) {
            for (int s = 0; s < backoff_sec && !g_stop; s++) {
                sleep(1);
                worker_reap_if_exited(&worker);
            }
            if (backoff_sec < 15) backoff_sec *= 2;
            continue;
        }

        // Drain any stale clip/inotify events from offline period
        uint8_t drain[256];
        while (read(g_clip_pipe[0], drain, sizeof(drain)) > 0) {}
        if (ino_fd >= 0) { while (read(ino_fd, drain, sizeof(drain)) > 0) {} }

        backoff_sec = 1;
        int64_t last_rx = mono_ms();
        int64_t last_ping = mono_ms();
        bool alive = true;

        while (alive && !g_stop) {
            worker_reap_if_exited(&worker);

            struct pollfd pfds[3];
            int nfds = 0;
            pfds[nfds++] = (struct pollfd){ .fd = sock, .events = POLLIN, .revents = 0 };
            pfds[nfds++] = (struct pollfd){ .fd = g_clip_pipe[0], .events = POLLIN, .revents = 0 };
            if (ino_fd >= 0) {
                pfds[nfds++] = (struct pollfd){ .fd = ino_fd, .events = POLLIN, .revents = 0 };
            }

            int pr = poll(pfds, nfds, 2000);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }

            int64_t now = mono_ms();
            if (now - last_rx > READ_TIMEOUT_SEC * 1000LL) {
                break; // heartbeat timeout
            }
            if (now - last_ping >= HEARTBEAT_SEC * 1000LL) {
                if (!send_frame(sock, MSG_PING, NULL, 0)) break;
                last_ping = now;
            }

            // 1. Incoming frame from Mac
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                uint8_t t = 0; uint8_t *buf = NULL; uint32_t len = 0;
                if (!recv_frame(sock, &t, &buf, &len, 15000)) {
                    free(buf);
                    break;
                }
                last_rx = mono_ms();
                if (t == MSG_PING) {
                    alive = send_frame(sock, MSG_PONG, NULL, 0);
                } else if (t == MSG_PONG) {
                    // ok
                } else if (t == MSG_OTA_BRIDGE && buf && len > 8 && len <= (2u * 1024u * 1024u + 8u)) {
                    if (is_hex8((const char *)buf)) {
                        char bh[9];
                        memcpy(bh, buf, 8);
                        bh[8] = '\0';
                        char new_jar[512];
                        char keep_base[64];
                        snprintf(keep_base, sizeof(keep_base), "fold-clip-bridge-%s.jar", bh);
                        snprintf(new_jar, sizeof(new_jar), "/data/local/tmp/%s", keep_base);
                        if (atomic_write_file(new_jar, buf + 8, len - 8, 0444)) {
                            worker_close(&worker);
                            snprintf(cur_bridge_jar, sizeof(cur_bridge_jar), "%s", new_jar);
                            snprintf(classpath, sizeof(classpath), "%s:%s", scrcpy_jar, cur_bridge_jar);
                            char wh[9] = {0};
                            const char *colon = strchr(cur_ver_tag, ':');
                            if (colon && (colon - cur_ver_tag) == 8) {
                                memcpy(wh, cur_ver_tag, 8);
                            } else {
                                snprintf(wh, sizeof(wh), "00000000");
                            }
                            snprintf(cur_ver_tag, sizeof(cur_ver_tag), "%s:%s", wh, bh);
                            cleanup_old_hashed_files("fold-clip-bridge-", ".jar", keep_base);
                            write_meta_file(cur_watch_bin, cur_bridge_jar, scrcpy_jar,
                                            tx_add_listener, tx_arg_count, cur_ver_tag);
                            alive = send_frame(sock, MSG_OTA_ACK, NULL, 0);
                        } else {
                            alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota bridge write failed", 23);
                        }
                    }
                } else if (t == MSG_OTA_WATCH && buf && len > 8 && len <= (2u * 1024u * 1024u + 8u)) {
                    if (is_hex8((const char *)buf)) {
                        char wh[9];
                        memcpy(wh, buf, 8);
                        wh[8] = '\0';
                        char new_bin[512];
                        char keep_base[64];
                        snprintf(keep_base, sizeof(keep_base), "fold-watch-%s", wh);
                        snprintf(new_bin, sizeof(new_bin), "/data/local/tmp/%s", keep_base);
                        if (atomic_write_file(new_bin, buf + 8, len - 8, 0755)) {
                            char bh[9] = {0};
                            const char *colon = strchr(cur_ver_tag, ':');
                            if (colon && strlen(colon + 1) == 8) {
                                memcpy(bh, colon + 1, 8);
                            } else {
                                snprintf(bh, sizeof(bh), "00000000");
                            }
                            char new_ver[64];
                            snprintf(new_ver, sizeof(new_ver), "%s:%s", wh, bh);
                            cleanup_old_hashed_files("fold-watch-", "", keep_base);
                            write_meta_file(new_bin, cur_bridge_jar, scrcpy_jar,
                                            tx_add_listener, tx_arg_count, new_ver);
                            (void)send_frame(sock, MSG_OTA_ACK, NULL, 0);
                            free(buf);
                            close(sock);
                            worker_close(&worker);
                            if (ino_fd >= 0) close(ino_fd);
                            close(g_clip_pipe[0]);
                            close(g_clip_pipe[1]);

                            // Pass token over anonymous pipe to stdin and execv in-place (same PID, zero disk secret)
                            int tpipe[2];
                            if (pipe(tpipe) == 0) {
                                char tline[66];
                                hex_encode32(token, tline);
                                tline[64] = '\n';
                                tline[65] = '\0';
                                ssize_t wr = write(tpipe[1], tline, 65);
                                (void)wr;
                                memset(tline, 0, sizeof(tline));
                                memset(token, 0, sizeof(token));
                                close(tpipe[1]);
                                dup2(tpipe[0], STDIN_FILENO);
                                if (tpipe[0] > STDIN_FILENO) close(tpipe[0]);

                                char port_s[16], tx_s[16], args_s[16];
                                snprintf(port_s, sizeof(port_s), "%d", port);
                                snprintf(tx_s, sizeof(tx_s), "%u", tx_add_listener);
                                snprintf(args_s, sizeof(args_s), "%d", tx_arg_count);
                                char *new_argv[] = {
                                    new_bin, (char *)mac_ip, port_s, (char *)shot_dir,
                                    (char *)scrcpy_jar, cur_bridge_jar, (char *)last_uri_file,
                                    tx_s, args_s, new_ver, NULL
                                };
                                execv(new_bin, new_argv);
                            }
                            _exit(126);
                        } else {
                            alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota watch write failed", 22);
                        }
                    }
                } else if (t == MSG_MAC_TEXT || t == MSG_MAC_IMG) {
                    suppress_clip_until = mono_ms() + 1500;
                    uint8_t rt = 0; uint8_t *rb = NULL; uint32_t rl = 0;
                    uint8_t wreq = (t == MSG_MAC_TEXT) ? WMSG_SET_TEXT : WMSG_SET_IMG;
                    if (worker_call(&worker, wreq, buf, len, &rt, &rb, &rl)) {
                        if (rt == MSG_ERR && rb && rl > 0) {
                            alive = send_frame(sock, MSG_ERR, rb, rl);
                        }
                        free(rb);
                    }
                    suppress_clip_until = mono_ms() + 800;
                }
                free(buf);
                if (!alive) break;
            }

            // 2. Native IClipboard callback triggered
            if (pfds[1].revents & POLLIN) {
                while (read(g_clip_pipe[0], drain, sizeof(drain)) > 0) {}
                if (mono_ms() >= suppress_clip_until) {
                    uint8_t rt = 0; uint8_t *rb = NULL; uint32_t rl = 0;
                    if (worker_call(&worker, WMSG_READ_CLIP, NULL, 0, &rt, &rb, &rl)) {
                        if (rt == MSG_FOLD_TEXT && rb && rl > 0) {
                            alive = send_frame(sock, MSG_FOLD_TEXT, rb, rl);
                        } else if (rt == MSG_FOLD_IMG && rb && rl > 1) {
                            if (!dedupe_image_bytes(rb + 1, rl - 1)) {
                                alive = send_frame(sock, MSG_FOLD_IMG, rb, rl);
                            }
                        } else if (rt == MSG_ERR && rb && rl > 0) {
                            alive = send_frame(sock, MSG_ERR, rb, rl);
                        }
                        free(rb);
                    }
                }
                if (!alive) break;
            }

            // 3. Kernel inotify new screenshot (handled purely in C, zero Java startup!)
            if (nfds >= 3 && (pfds[2].revents & POLLIN)) {
                char ibuf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
                ssize_t inlen;
                while ((inlen = read(ino_fd, ibuf, sizeof(ibuf))) > 0) {
                    ssize_t off = 0;
                    while (off < inlen) {
                        struct inotify_event *ev = (struct inotify_event *)(ibuf + off);
                        if (ev->len > 0) {
                            if (!handle_screenshot_file(sock, shot_dir, ev->name)) {
                                alive = false;
                                break;
                            }
                        }
                        off += (ssize_t)(sizeof(struct inotify_event) + ev->len);
                    }
                    if (!alive) break;
                }
            }
        }

        close(sock);
    }

    worker_close(&worker);
    if (ino_fd >= 0) close(ino_fd);
    close(g_clip_pipe[0]);
    close(g_clip_pipe[1]);
    memset(token, 0, sizeof(token));
    return 0;
}
