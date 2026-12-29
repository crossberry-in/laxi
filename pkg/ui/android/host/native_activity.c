// C23 Android ANativeActivity host shell driving `ui.android.Surface<Msg>`.
//
// Each activity owns a `LaxiAndroidHost` stored in `activity->instance` (no global
// singleton surface). Every host callback entrypoint pins `pin_depth` so re-entrant
// `onDestroy` or window replacement never frees the host or destroys a renderer while a
// caller is on the stack; retired renderers, deferred host teardown, and deferred window
// configures drain in FIFO order when the outermost pin unwinds. Monotonic non-zero
// `window_gen` and `input_queue_gen` counters guard against stale pointers and ABA reuse.
// Laxi `WindowHost` callbacks are resolved only while an event dispatch is actively in
// flight on the host's UI thread through a bounded, handle-keyed borrow table
// (`UI_MAX_WINDOWS` slots). Queued `AChoreographer` and `ALooper` callbacks hold a
// generation-tagged slot token rather than a raw pointer so callbacks arriving after
// `onDestroy` are ignored without dereferencing freed memory.
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <android/choreographer.h>
#include <android/configuration.h>
#include <android/input.h>
#include <android/keycodes.h>
#include <android/log.h>
#include <android/looper.h>
#include <android/native_activity.h>
#include <android/native_window.h>

#include "../AndroidApp.h"
#include "android_renderer.h"
#include "image_store.h"
#include "font_assets.h"

#define LAXI_ANDROID_LOG_TAG            "LaxiAndroid"
// Keep instance-state snapshots safely below Android's shared ~1 MiB per-process Binder
// transaction buffer (TransactionTooLargeException); persist larger state externally under
// `activity->internalDataPath`.
#define LAXI_ANDROID_MAX_SNAPSHOT_BYTES    (512u * 1024u)
#define LAXI_ANDROID_MAX_CONFIGURE_REPLAYS 4u
#define LAXI_ANDROID_DRAG_SLOP_DP          7.0f
#define LAXI_ANDROID_WHEEL_NOTCH_DP        24.0f
#define LAXI_ANDROID_MIN_SCALE             0.5f
#define LAXI_ANDROID_MAX_SCALE             8.0f

#ifndef AMOTION_EVENT_FLAG_CANCELED
#define AMOTION_EVENT_FLAG_CANCELED 0x20
#endif

#ifndef AKEY_EVENT_FLAG_CANCELED
#define AKEY_EVENT_FLAG_CANCELED 0x20
#endif

#ifndef LAXI_ANDROID_EXPORT
#if defined(__GNUC__) || defined(__clang__)
#define LAXI_ANDROID_EXPORT __attribute__((visibility("default")))
#else
#define LAXI_ANDROID_EXPORT
#endif
#endif

_Static_assert(sizeof(uintptr_t) >= sizeof(uint64_t), "frame token requires 64-bit uintptr_t");
_Static_assert(UI_MAX_WINDOWS >= 1u, "UI_MAX_WINDOWS must be >= 1");
_Static_assert(UI_MAX_WINDOWS <= 0xFFFFu, "UI_MAX_WINDOWS must be <= 0xFFFF");
_Static_assert(LAXI_ANDROID_REQ_DRAGGING == 16u, "LAXI_ANDROID_REQ_DRAGGING must be bit 4 (16u)");
_Static_assert(
    (LAXI_ANDROID_REQ_DRAGGING &
     (LAXI_ANDROID_REQ_WANTS_FRAME | LAXI_ANDROID_REQ_WANTS_KEYBOARD |
      LAXI_ANDROID_REQ_SNAPSHOT | LAXI_ANDROID_REQ_HANDLED)) == 0u,
    "LAXI_ANDROID_REQ_DRAGGING must not overlap bits 0..3");
_Static_assert(
    LAXI_ANDROID_REQ_DRAGGING < (1u << LAXI_ANDROID_EDITOR_BYTES_SHIFT),
    "LAXI_ANDROID_REQ_DRAGGING must fit below editor byte budget shift");

typedef struct LaxiAndroidRetiredNode {
    LaxiAndroidRenderer           *renderer;
    ANativeWindow                  *window;
    LaxiAndroidRendererOps         ops;
    struct LaxiAndroidRetiredNode *next;
} LaxiAndroidRetiredNode;

typedef struct LaxiAndroidHost {
    ANativeActivity            *activity;
    ANativeWindow              *window;
    AInputQueue                *input_queue;
    AInputEvent                *pending_input_event;
    ALooper                    *looper;
    AChoreographer             *choreographer;
    AConfiguration             *config;
    pthread_t                   ui_thread;
    uint64_t                    handle;
    uint64_t                    frame_token;
    uint64_t                    window_gen;
    uint64_t                    input_queue_gen;
    uint64_t                    last_now_ns;
    uint32_t                    pin_depth;
    LaxiAndroidRenderer       *renderer;
    LaxiAndroidRendererOps     renderer_ops;
    LaxiAndroidRetiredNode    *renderer_retire_node;
    LaxiAndroidRetiredNode    *retired_head;
    LaxiAndroidRetiredNode    *retired_tail;
    uint8_t                    *saved_state;
    size_t                      saved_state_len;
    uint32_t                    width_px;
    uint32_t                    height_px;
    float                       scale;
    int32_t                     active_pointer_id;
    float                       origin_x_dp;
    float                       origin_y_dp;
    float                       previous_y_dp;
    AndroidImages               images;
    LaxiAndroidFonts           fonts;
    bool                        has_renderer;
    bool                        dragging;
    // `grabbed`: EV_DOWN returned LAXI_ANDROID_REQ_DRAGGING (active View.on_drag).
    // `sliding`: sideways movement locked this touch to the control instead of scrolling.
    bool                        grabbed;
    bool                        sliding;
    bool                        configured;
    bool                        configure_pending;
    bool                        blur_pending;
    bool                        configure_force_resize;
    bool                        configure_in_flight;
    bool                        draining_retired;
    bool                        paused;
    bool                        stopped;
    bool                        destroyed;
    bool                        destroy_pending;
    bool                        trapped;
    bool                        event_in_flight;
    bool                        wants_frame;
    bool                        frame_posted;
    bool                        retry;
    bool                        window_focused;
    bool                        wants_keyboard;
    bool                        keyboard_open;
    bool                        keyboard_dismissed;
    bool                        keyboard_shown_in_tap;
    bool                        keyboard_retry_show;
    bool                        keyboard_show_rejected;
    bool                        keyboard_sync_in_flight;
    uint64_t                    keyboard_dismiss_seq;
    uint64_t                    keyboard_show_seq;
    uint64_t                    keyboard_reset_seq;
    // Snapshotted at AMOTION_EVENT_ACTION_DOWN; deliberately not reset by laxi_android_reset_pointer (which runs right before EV_UP).
    uint64_t                    tap_keyboard_dismiss_seq;
    // Set solely around the EV_UP dispatch after a sideways slide; consumed in laxi_android_dispatch_pinned.
    bool                        tap_was_sliding;
    // LAXI_ANDROID_REQ_HANDLED from the latest LAXI_ANDROID_EV_KEY.
    bool                        key_handled;
    // The app used the current Back press, so its repeats and UP stay away from Android too.
    bool                        back_captured;
#ifdef LAXI_ANDROID_VIEW
    bool                        encoded, translucent;
    bool                        view_presented;
    // -2 = not reported on this event, -1 = no timer, 0 = immediate, > 0 = relative delay ns.
    int64_t                     next_wake_delay_ns;
    // -1 = not reported on this event; else (hz_milli << 32) | kind (kind 0..4, hz_milli 0..1000000).
    int64_t                     frame_rate_hint;
    // Local references borrowed only during the JNI tick call.
    JNIEnv                     *view_env;
    jbooleanArray               surface_live;
#endif
} LaxiAndroidHost;

static void laxi_android_pin(LaxiAndroidHost *host);

typedef struct LaxiAndroidBorrow {
    uint64_t          handle;
    LaxiAndroidHost *host;
    pthread_t         thread;
} LaxiAndroidBorrow;

typedef struct LaxiAndroidHostSlot {
    LaxiAndroidHost *host;
    uint32_t          gen;
    pthread_t         ui_thread;
} LaxiAndroidHostSlot;

static pthread_mutex_t         g_ops_mu = PTHREAD_MUTEX_INITIALIZER;
static LaxiAndroidRendererOps g_renderer_ops;
static bool                    g_has_renderer_ops = false;

static pthread_mutex_t    g_borrow_mu = PTHREAD_MUTEX_INITIALIZER;
static LaxiAndroidBorrow g_borrows[UI_MAX_WINDOWS];

static pthread_mutex_t      g_slot_mu = PTHREAD_MUTEX_INITIALIZER;
static LaxiAndroidHostSlot g_host_slots[UI_MAX_WINDOWS];
static uint32_t             g_host_next_gen = 1u;

LAXI_ANDROID_EXPORT void laxi_android_set_renderer_ops(const LaxiAndroidRendererOps *ops) {
    pthread_mutex_lock(&g_ops_mu);
    if (ops != NULL) {
        g_renderer_ops = *ops;
        g_has_renderer_ops = true;
    } else {
        memset(&g_renderer_ops, 0, sizeof(g_renderer_ops));
        g_has_renderer_ops = false;
    }
    pthread_mutex_unlock(&g_ops_mu);
}

static bool laxi_android_copy_renderer_ops(LaxiAndroidRendererOps *out) {
    pthread_mutex_lock(&g_ops_mu);
    bool has = g_has_renderer_ops;
    if (has) {
        *out = g_renderer_ops;
    } else {
        memset(out, 0, sizeof(*out));
    }
    pthread_mutex_unlock(&g_ops_mu);
    return has;
}

static uint64_t laxi_android_slot_alloc(LaxiAndroidHost *host) {
    uint64_t token = 0uLL;
    pthread_mutex_lock(&g_slot_mu);
    for (uint32_t i = 0u; i < UI_MAX_WINDOWS; i++) {
        if (g_host_slots[i].host == NULL) {
            uint32_t gen = g_host_next_gen++;
            if (gen == 0u) gen = g_host_next_gen++;
            g_host_slots[i].host = host;
            g_host_slots[i].gen = gen;
            g_host_slots[i].ui_thread = pthread_self();
            token = ((uint64_t)gen << 32) | (uint64_t)(i + 1u);
            break;
        }
    }
    pthread_mutex_unlock(&g_slot_mu);
    return token;
}

static void laxi_android_slot_release(uint64_t token) {
    uint32_t gen = (uint32_t)(token >> 32);
    uint32_t low = (uint32_t)(token & 0xFFFFFFFFuLL);
    if (gen == 0u || low == 0u || low > UI_MAX_WINDOWS) return;
    pthread_mutex_lock(&g_slot_mu);
    LaxiAndroidHostSlot *slot = &g_host_slots[low - 1u];
    if (slot->gen == gen) {
        slot->host = NULL;
        slot->gen = 0u;
    }
    pthread_mutex_unlock(&g_slot_mu);
}

static LaxiAndroidHost *laxi_android_host_from_token(uint64_t token) {
    uint32_t gen = (uint32_t)(token >> 32);
    uint32_t low = (uint32_t)(token & 0xFFFFFFFFuLL);
    if (gen == 0u || low == 0u || low > UI_MAX_WINDOWS) return NULL;
    LaxiAndroidHost *host = NULL;
    pthread_mutex_lock(&g_slot_mu);
    LaxiAndroidHostSlot *slot = &g_host_slots[low - 1u];
    if (slot->host != NULL && slot->gen == gen && pthread_equal(slot->ui_thread, pthread_self()) != 0) {
        host = slot->host;
    }
    pthread_mutex_unlock(&g_slot_mu);
    return host;
}

static LaxiAndroidHost *laxi_android_borrow_lookup_pinned(uint64_t h) {
    if (h == 0uLL) return NULL;
    pthread_t self = pthread_self();
    LaxiAndroidHost *found = NULL;
    pthread_mutex_lock(&g_borrow_mu);
    for (uint32_t i = 0u; i < UI_MAX_WINDOWS; i++) {
        if (g_borrows[i].handle == h &&
            g_borrows[i].host != NULL &&
            pthread_equal(g_borrows[i].thread, self) != 0) {
            LaxiAndroidHost *cand = g_borrows[i].host;
            if (cand->event_in_flight && cand->handle == h && !cand->destroyed) {
                laxi_android_pin(cand);
                found = cand;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_borrow_mu);
    return found;
}

static bool laxi_android_borrow_insert(uint64_t h, LaxiAndroidHost *host, pthread_t self, uint32_t *slot_out) {
    uint32_t free_idx = UI_MAX_WINDOWS;
    pthread_mutex_lock(&g_borrow_mu);
    for (uint32_t i = 0u; i < UI_MAX_WINDOWS; i++) {
        if (g_borrows[i].host == NULL) {
            if (free_idx == UI_MAX_WINDOWS) free_idx = i;
        } else if (g_borrows[i].handle == h || g_borrows[i].host == host) {
            pthread_mutex_unlock(&g_borrow_mu);
            return false;
        }
    }
    if (free_idx == UI_MAX_WINDOWS) {
        pthread_mutex_unlock(&g_borrow_mu);
        return false;
    }
    g_borrows[free_idx].handle = h;
    g_borrows[free_idx].host = host;
    g_borrows[free_idx].thread = self;
    pthread_mutex_unlock(&g_borrow_mu);
    *slot_out = free_idx;
    return true;
}

static void laxi_android_borrow_remove(uint32_t slot, uint64_t h, LaxiAndroidHost *host) {
    if (slot >= UI_MAX_WINDOWS) return;
    pthread_mutex_lock(&g_borrow_mu);
    if (g_borrows[slot].host == host && g_borrows[slot].handle == h) {
        g_borrows[slot].handle = 0uLL;
        g_borrows[slot].host = NULL;
    }
    pthread_mutex_unlock(&g_borrow_mu);
}

static void laxi_android_borrow_purge_host(LaxiAndroidHost *host) {
    pthread_mutex_lock(&g_borrow_mu);
    for (uint32_t i = 0u; i < UI_MAX_WINDOWS; i++) {
        if (g_borrows[i].host == host) {
            g_borrows[i].handle = 0uLL;
            g_borrows[i].host = NULL;
        }
    }
    pthread_mutex_unlock(&g_borrow_mu);
}

static uint64_t laxi_android_mono_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0) {
        return 0uLL;
    }
    return (uint64_t)ts.tv_sec * 1000000000uLL + (uint64_t)ts.tv_nsec;
}

static uint64_t laxi_android_event_ns(int64_t raw_ns) {
    return raw_ns > 0 ? (uint64_t)raw_ns : laxi_android_mono_ns();
}

static float laxi_android_read_scale(AConfiguration *config) {
    if (config == NULL) return 1.0f;
    int32_t density = AConfiguration_getDensity(config);
    if (density <= 0 ||
        density == ACONFIGURATION_DENSITY_DEFAULT ||
        density == ACONFIGURATION_DENSITY_ANY ||
        density == ACONFIGURATION_DENSITY_NONE) {
        return 1.0f;
    }
    float scale = (float)density / 160.0f;
    if (scale < LAXI_ANDROID_MIN_SCALE) return LAXI_ANDROID_MIN_SCALE;
    if (scale > LAXI_ANDROID_MAX_SCALE) return LAXI_ANDROID_MAX_SCALE;
    return scale;
}

static int32_t laxi_android_fixed16_dp(float dp) {
    if (!isfinite(dp)) return 0;
    double scaled = (double)dp * 16.0;
    if (scaled >= (double)INT32_MAX) return INT32_MAX;
    if (scaled <= (double)INT32_MIN) return INT32_MIN;
    return (int32_t)llround(scaled);
}

static int32_t laxi_android_fixed16_px(float px, float scale) {
    if (!isfinite(px) || !isfinite(scale) || scale <= 0.0f) return 0;
    return laxi_android_fixed16_dp(px / scale);
}

static void laxi_android_on_frame_ns(int64_t frame_time_ns, void *data);

#if defined(__ANDROID_API__) && __ANDROID_API__ >= 29
static void laxi_android_frame_cb64(int64_t frame_time_ns, void *data) {
    laxi_android_on_frame_ns(frame_time_ns, data);
}
#else
static void laxi_android_frame_cb(long frame_time_ns, void *data) {
    laxi_android_on_frame_ns((int64_t)frame_time_ns, data);
}
#endif

static void laxi_android_post_frame(LaxiAndroidHost *host) {
    if (!host || host->frame_posted || host->stopped || host->destroyed ||
        host->trapped || host->window == NULL || host->frame_token == 0uLL) {
        return;
    }
    if (host->choreographer == NULL) {
        host->choreographer = AChoreographer_getInstance();
        if (host->choreographer == NULL) return;
    }
    host->frame_posted = true;
    void *token_ptr = (void *)(uintptr_t)host->frame_token;
#if defined(__ANDROID_API__) && __ANDROID_API__ >= 29
    AChoreographer_postFrameCallback64(host->choreographer, laxi_android_frame_cb64, token_ptr);
#else
    AChoreographer_postFrameCallback(host->choreographer, laxi_android_frame_cb, token_ptr);
#endif
}

static void laxi_android_schedule_frame(LaxiAndroidHost *host) {
    if (!host || !host->wants_frame || !host->configured || host->paused) {
        return;
    }
    laxi_android_post_frame(host);
}

static uint64_t laxi_android_next_gen(uint64_t *gen) {
    uint64_t next = *gen + 1uLL;
    if (next == 0uLL) next = 1uLL;
    *gen = next;
    return next;
}

static void laxi_android_push_retired_node(
    LaxiAndroidHost *host, LaxiAndroidRetiredNode *node) {
    if (host == NULL || node == NULL) return;
    node->next = NULL;
    if (host->retired_tail != NULL) {
        host->retired_tail->next = node;
    } else {
        host->retired_head = node;
    }
    host->retired_tail = node;
}

static void laxi_android_retire_renderer(LaxiAndroidHost *host) {
    if (host == NULL || host->renderer == NULL) return;
    LaxiAndroidRenderer *r = host->renderer;
    LaxiAndroidRendererOps ops = host->renderer_ops;
    LaxiAndroidRetiredNode *node = host->renderer_retire_node;
    host->renderer = NULL;
    host->has_renderer = false;
    host->renderer_retire_node = NULL;
    memset(&host->renderer_ops, 0, sizeof(host->renderer_ops));
    if (node == NULL) return;
    node->renderer = r;
    node->ops = ops;
    laxi_android_push_retired_node(host, node);
}

static LaxiAndroidRetiredNode *laxi_android_pop_retired(LaxiAndroidHost *host) {
    LaxiAndroidRetiredNode *node = host->retired_head;
    if (node == NULL) return NULL;
    host->retired_head = node->next;
    if (host->retired_head == NULL) {
        host->retired_tail = NULL;
    }
    node->next = NULL;
    return node;
}

static void laxi_android_configure_window_pinned(LaxiAndroidHost *host, bool force_resize);
static bool laxi_android_dispatch_pinned(
    LaxiAndroidHost *host, uint32_t kind, uint32_t mods, int32_t a, int32_t b,
    uint64_t now_ns, const uint8_t *text, size_t text_len, bool allow_paused);
static bool laxi_android_sync_keyboard(LaxiAndroidHost *host);
static int laxi_android_pending_keyboard_action(const LaxiAndroidHost *host);

static void laxi_android_pin(LaxiAndroidHost *host) {
    host->pin_depth++;
}

// Releases one lifetime pin on `host`. Returns true if `host` is still alive and not
// destroyed after unpinning; returns false if `host` is destroyed (deferred under an
// outer pin) or was just freed by this outermost unpin. Callers must not touch `host`
// after this returns false.
static bool laxi_android_unpin(LaxiAndroidHost *host) {
    if (host == NULL) return false;
    if (host->pin_depth > 1u) {
        host->pin_depth--;
        return !host->destroyed;
    }
    // Keep pin_depth == 1 while draining so nested callbacks triggered by renderer
    // destruction, surface close, or deferred configure defer their own teardown.
    uint32_t configure_replays = 0u;
    uint32_t keyboard_sync_replays = 0u;
    bool blur_dispatched = false;
    for (;;) {
        LaxiAndroidRetiredNode *node = laxi_android_pop_retired(host);
        if (node != NULL) {
            LaxiAndroidRenderer *r = node->renderer;
            ANativeWindow *win = node->window;
            LaxiAndroidRendererOps ops = node->ops;
            free(node);
            host->draining_retired = true;
            if (ops.destroy != NULL && r != NULL) {
                ops.destroy(r);
            }
            if (win != NULL) {
                ANativeWindow_release(win);
            }
            host->draining_retired = false;
            continue;
        }
        if (host->destroy_pending) {
            if (host->renderer != NULL) {
                laxi_android_retire_renderer(host);
                continue;
            }
            laxi_android_borrow_purge_host(host);
            if (host->handle != 0uLL) {
                uint64_t h = host->handle;
                host->handle = 0uLL;
                (void)laxi_android_close(h);
                continue;
            }
            if (host->config != NULL) {
                AConfiguration_delete(host->config);
                host->config = NULL;
            }
            free(host->saved_state);
            host->saved_state = NULL;
            host->saved_state_len = 0;
            for (uint32_t id = 1; id <= ANDROID_IMAGE_SLOTS; id++) android_image_release(&host->images, id);
            free(host);
            return false;
        }
        if (host->configure_pending && !host->stopped && !host->destroyed &&
            !host->event_in_flight && !host->configure_in_flight &&
            !host->draining_retired && !host->trapped && host->window != NULL) {
            if (configure_replays >= LAXI_ANDROID_MAX_CONFIGURE_REPLAYS) {
                __android_log_print(
                    ANDROID_LOG_WARN,
                    LAXI_ANDROID_LOG_TAG,
                    "Deferring window configure after %u consecutive replays",
                    configure_replays);
                laxi_android_post_frame(host);
                break;
            }
            configure_replays++;
            bool force = host->configure_force_resize;
            host->configure_pending = false;
            host->configure_force_resize = false;
            laxi_android_configure_window_pinned(host, force);
            continue;
        }
        if (host->blur_pending && !blur_dispatched && !host->stopped && !host->destroyed &&
            !host->trapped && host->configured && !host->event_in_flight &&
            !host->configure_in_flight && !host->draining_retired &&
            host->retired_head == NULL && host->window != NULL) {
            blur_dispatched = true;
            host->blur_pending = false;
            (void)laxi_android_dispatch_pinned(
                host, LAXI_ANDROID_EV_BLUR, 0u, 0, 0, laxi_android_mono_ns(), NULL, 0, true);
            continue;
        }
        if (keyboard_sync_replays < LAXI_ANDROID_MAX_CONFIGURE_REPLAYS &&
            laxi_android_pending_keyboard_action(host) != 0) {
            if (laxi_android_sync_keyboard(host)) {
                keyboard_sync_replays++;
                continue;
            }
            // A rejected showSoftInput returns false so a plain unpin exits without replaying
            // or posting frames, but re-entrant teardown, configure, or blur work it triggered
            // must still drain before pin_depth drops.
            if (host->destroyed || host->retired_head != NULL ||
                host->configure_pending || (host->blur_pending && !blur_dispatched)) {
                continue;
            }
        }
        break;
    }
    bool pending_keyboard = keyboard_sync_replays >= LAXI_ANDROID_MAX_CONFIGURE_REPLAYS &&
                            laxi_android_pending_keyboard_action(host) != 0;
    if (!host->paused && !host->stopped && !host->destroyed && !host->trapped &&
        host->configured && host->window != NULL &&
        ((host->blur_pending && blur_dispatched) || pending_keyboard)) {
        laxi_android_post_frame(host);
    }
    host->pin_depth = 0u;
    return true;
}

static void laxi_android_reset_pointer(LaxiAndroidHost *host) {
    host->active_pointer_id = -1;
    host->dragging = false;
    host->grabbed = false;
    host->sliding = false;
}

// Returns +1 to call showSoftInput, -1 to call hideSoftInput, or 0 for no-op.
// Defers showing until focused, resumed, and not user-dismissed; re-shows when
// keyboard_retry_show is set; always permits hide while keyboard_open is true.
// A rejected show attempt suppresses further shows through keyboard_show_rejected until it
// is cleared by focus gain, resume, an explicit tap, a wants_keyboard false-to-true
// transition, or a surface reset/replacement.
static inline int laxi_android_keyboard_action(
    bool wants_keyboard,
    bool keyboard_open,
    bool keyboard_dismissed,
    bool keyboard_retry_show,
    bool keyboard_show_rejected,
    bool window_focused,
    bool paused,
    bool stopped) {
    if (wants_keyboard) {
        if (window_focused && !paused && !stopped && !keyboard_dismissed &&
            !keyboard_show_rejected && (!keyboard_open || keyboard_retry_show)) {
            return 1;
        }
        return 0;
    }
    return keyboard_open ? -1 : 0;
}

static inline bool laxi_android_can_sync_keyboard(const LaxiAndroidHost *host) {
    return !host->event_in_flight && !host->configure_in_flight &&
           !host->draining_retired && !host->configure_pending &&
           !host->blur_pending && host->retired_head == NULL &&
           !host->keyboard_sync_in_flight;
}

static inline void laxi_android_bump_keyboard_show_seq(LaxiAndroidHost *host) {
    host->keyboard_show_rejected = false;
    host->keyboard_show_seq++;
}

static void laxi_android_reset_surface_keyboard(LaxiAndroidHost *host) {
    host->wants_keyboard = false;
    host->keyboard_shown_in_tap = false;
    host->keyboard_retry_show = host->keyboard_open;
    host->keyboard_reset_seq++;
    laxi_android_bump_keyboard_show_seq(host);
}

static void laxi_android_note_back_dismiss(LaxiAndroidHost *host) {
    if (host->window_focused && host->configured &&
        !host->paused && !host->stopped && !host->trapped &&
        host->keyboard_open) {
        host->keyboard_open = false;
        host->keyboard_retry_show = false;
        laxi_android_bump_keyboard_show_seq(host);
        host->keyboard_dismissed = host->wants_keyboard;
        host->keyboard_shown_in_tap = false;
        host->keyboard_dismiss_seq++;
    }
}

static int laxi_android_pending_keyboard_action(const LaxiAndroidHost *host) {
    if (host == NULL || host->destroyed || host->trapped || host->activity == NULL) return 0;
    if (!host->configured || host->window == NULL) return 0;
    if (!laxi_android_can_sync_keyboard(host)) return 0;
    return laxi_android_keyboard_action(
        host->wants_keyboard,
        host->keyboard_open,
        host->keyboard_dismissed,
        host->keyboard_retry_show,
        host->keyboard_show_rejected,
        host->window_focused,
        host->paused,
        host->stopped);
}

static bool laxi_android_jni_clear_exception(JNIEnv *env) {
    if (!(*env)->ExceptionCheck(env)) return false;
    (*env)->ExceptionClear(env);
    return true;
}

static void laxi_android_jni_delete_local(JNIEnv *env, jobject object) {
    if (object != NULL) (*env)->DeleteLocalRef(env, object);
}

static jmethodID laxi_android_jni_method(
    JNIEnv *env, jobject object, const char *name, const char *signature) {
    jclass clazz = (*env)->GetObjectClass(env, object);
    if (laxi_android_jni_clear_exception(env) || clazz == NULL) {
        laxi_android_jni_delete_local(env, clazz);
        return NULL;
    }
    jmethodID method = (*env)->GetMethodID(env, clazz, name, signature);
    bool failed = laxi_android_jni_clear_exception(env) || method == NULL;
    laxi_android_jni_delete_local(env, clazz);
    return failed ? NULL : method;
}

static JNIEnv *laxi_android_jni_env(ANativeActivity *activity, bool *attached) {
    *attached = false;
    if (activity->env != NULL) return activity->env;
    JavaVM *vm = activity->vm;
    if (vm == NULL) return NULL;
    void *raw = NULL;
    jint rc = (*vm)->GetEnv(vm, &raw, JNI_VERSION_1_6);
    if (rc == JNI_OK) return (JNIEnv *)raw;
    if (rc != JNI_EDETACHED) return NULL;
    JNIEnv *env = NULL;
    if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return NULL;
    if (env == NULL) {
        (void)(*vm)->DetachCurrentThread(vm);
        return NULL;
    }
    *attached = true;
    return env;
}

// NativeActivity's content view is not the input method's served view. Request the IME
// on the window DecorView instead, and use its window token when hiding.
static bool laxi_android_jni_keyboard(ANativeActivity *activity, JNIEnv *env, bool show) {
    bool ok = false;
    jobject imm = NULL;
    jobject window = NULL;
    jobject decor = NULL;
    jobject token = NULL;
    jstring service = NULL;
    jmethodID method = laxi_android_jni_method(
        env, activity->clazz, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;");
    if (method == NULL) goto done;
    service = (*env)->NewStringUTF(env, "input_method");
    if (laxi_android_jni_clear_exception(env) || service == NULL) goto done;
    imm = (*env)->CallObjectMethod(env, activity->clazz, method, service);
    if (laxi_android_jni_clear_exception(env) || imm == NULL) goto done;

    method = laxi_android_jni_method(
        env, activity->clazz, "getWindow", "()Landroid/view/Window;");
    if (method == NULL) goto done;
    window = (*env)->CallObjectMethod(env, activity->clazz, method);
    if (laxi_android_jni_clear_exception(env) || window == NULL) goto done;
    method = laxi_android_jni_method(env, window, "getDecorView", "()Landroid/view/View;");
    if (method == NULL) goto done;
    decor = (*env)->CallObjectMethod(env, window, method);
    if (laxi_android_jni_clear_exception(env) || decor == NULL) goto done;

    if (show) {
        method = laxi_android_jni_method(
            env, imm, "showSoftInput", "(Landroid/view/View;I)Z");
        if (method == NULL) goto done;
        jboolean shown = (*env)->CallBooleanMethod(env, imm, method, decor, (jint)0);
        if (laxi_android_jni_clear_exception(env)) goto done;
        ok = shown == JNI_TRUE;
    } else {
        method = laxi_android_jni_method(
            env, decor, "getWindowToken", "()Landroid/os/IBinder;");
        if (method == NULL) goto done;
        token = (*env)->CallObjectMethod(env, decor, method);
        if (laxi_android_jni_clear_exception(env) || token == NULL) goto done;
        method = laxi_android_jni_method(
            env, imm, "hideSoftInputFromWindow", "(Landroid/os/IBinder;I)Z");
        if (method == NULL) goto done;
        jboolean hidden = (*env)->CallBooleanMethod(env, imm, method, token, (jint)0);
        if (laxi_android_jni_clear_exception(env)) goto done;
        ok = hidden == JNI_TRUE;
    }

done:
    laxi_android_jni_delete_local(env, token);
    laxi_android_jni_delete_local(env, decor);
    laxi_android_jni_delete_local(env, window);
    laxi_android_jni_delete_local(env, imm);
    laxi_android_jni_delete_local(env, service);
    return ok;
}

// Caller must hold a pin on `host`. Returns true if hide ran, show succeeded, or a re-entrant
// keyboard lifecycle/trigger transition occurred during the call (`keyboard_show_seq` changed),
// or false if nothing ran or a show request was rejected with no newer transition.
static bool laxi_android_sync_keyboard(LaxiAndroidHost *host) {
    int act = laxi_android_pending_keyboard_action(host);
    if (act == 0) return false;
    host->keyboard_retry_show = false;
    uint64_t show_seq = host->keyboard_show_seq;
    uint64_t wgen = host->window_gen;
    uint64_t reset_seq = host->keyboard_reset_seq;
    if (act > 0) {
        host->keyboard_shown_in_tap = true;
    }
    ANativeActivity *activity = host->activity;
    host->keyboard_sync_in_flight = true;
    bool attached = false;
    JNIEnv *env = activity->clazz != NULL ? laxi_android_jni_env(activity, &attached) : NULL;
    bool shown = true;
    if (env != NULL) {
        shown = laxi_android_jni_keyboard(activity, env, act > 0);
        if (attached) (void)(*activity->vm)->DetachCurrentThread(activity->vm);
    } else if (act > 0) {
        ANativeActivity_showSoftInput(activity, ANATIVEACTIVITY_SHOW_SOFT_INPUT_IMPLICIT);
    } else {
        ANativeActivity_hideSoftInput(activity, ANATIVEACTIVITY_HIDE_SOFT_INPUT_IMPLICIT_ONLY);
    }
    bool seq_changed = host->keyboard_show_seq != show_seq;
    if (act < 0) {
        host->keyboard_open = false;
    } else if (shown) {
        if (!seq_changed) {
            host->keyboard_open = true;
        } else if (!host->paused && !host->stopped && !host->destroyed &&
                   !host->trapped && !host->keyboard_dismissed) {
            // Keep keyboard_open with keyboard_retry_show across a mid-call surface
            // replacement or focus/pause-resume reset so a replacement or resumed surface
            // re-shows when it still wants the keyboard (and still hides if it drops
            // wants_keyboard). The !trapped guard prevents a stale success from
            // restoring keyboard_open on a trapped host.
            host->keyboard_open = true;
            if ((host->window_gen != wgen || host->keyboard_reset_seq != reset_seq) &&
                (host->window_focused || host->window_gen != wgen)) {
                host->keyboard_retry_show = true;
            }
        }
    } else {
        host->keyboard_open = false;
        if (!seq_changed) {
            // A rejected showSoftInput must not spin: setting keyboard_retry_show would make
            // laxi_android_unpin replay synchronously up to the configure replay cap and post
            // AChoreographer frames on every vsync. Latch keyboard_show_rejected instead and
            // return false so unpin drops the pin with no replay or frame. Guarding on
            // !seq_changed and live pending-action state avoids dropping re-entrant ABA
            // transitions (focus 0->1, pause->resume, wants 1->0->1, tap) or latching after
            // teardown, dismissal, or deconfiguration.
            host->keyboard_show_rejected =
                host->wants_keyboard && host->window_focused &&
                !host->paused && !host->stopped && !host->destroyed &&
                host->configured && host->window != NULL && !host->trapped &&
                !host->keyboard_dismissed;
        }
    }
    host->keyboard_sync_in_flight = false;
    return act < 0 || shown || seq_changed;
}

// Caller must hold a pin on `host`. Returns true if `host` is not destroyed after
// dispatch or skip, and false if `host` is NULL or was marked destroyed during dispatch.
static bool laxi_android_dispatch_pinned(
    LaxiAndroidHost *host,
    uint32_t kind,
    uint32_t mods,
    int32_t a,
    int32_t b,
    uint64_t now_ns,
    const uint8_t *text,
    size_t text_len,
    bool allow_paused) {
    if (host == NULL || host->destroyed) return false;
    pthread_t self = pthread_self();
    if (host->stopped || host->trapped || !host->configured ||
        (host->paused && !allow_paused) || host->window == NULL ||
        host->handle == 0uLL || host->event_in_flight ||
        host->configure_in_flight || host->draining_retired ||
        pthread_equal(host->ui_thread, self) == 0) {
        return true;
    }
    uint64_t handle = host->handle;
    uint64_t wgen = host->window_gen;
    uint32_t slot = 0u;
    if (!laxi_android_borrow_insert(handle, host, self, &slot)) {
        return true;
    }
    if (now_ns < host->last_now_ns) {
        now_ns = host->last_now_ns;
    }
    host->last_now_ns = now_ns;
    uint64_t tap_dismiss_seq = host->tap_keyboard_dismiss_seq;
    bool tap_was_sliding = host->tap_was_sliding;
    host->tap_was_sliding = false;
    host->event_in_flight = true;
    uint32_t req = laxi_android_event(handle, kind, mods, a, b, now_ns, false, text, text_len);
    laxi_android_borrow_remove(slot, handle, host);
    host->event_in_flight = false;

    if (host->destroyed) {
        return false;
    }

    if (laxi_last_trap_code() != 0) {
        const char *msg = laxi_last_trap_msg();
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Laxi frame failed: %s",
            msg != NULL ? msg : "");
        host->trapped = true;
        host->wants_frame = false;
        host->retry = false;
        host->grabbed = false;
        host->sliding = false;
        host->configure_pending = false;
        host->configure_force_resize = false;
        host->blur_pending = false;
        host->wants_keyboard = false;
        host->keyboard_open = false;
        host->keyboard_dismissed = false;
        host->keyboard_shown_in_tap = false;
        host->keyboard_retry_show = false;
        laxi_android_bump_keyboard_show_seq(host);
        return true;
    }

    if (kind == LAXI_ANDROID_EV_KEY) {
        host->key_handled = (req & LAXI_ANDROID_REQ_HANDLED) != 0u;
    }

    if (host->stopped || !host->configured ||
        host->window == NULL || host->window_gen != wgen) {
        host->wants_frame = false;
        host->retry = false;
        host->grabbed = false;
        host->sliding = false;
        return true;
    }

    if (kind == LAXI_ANDROID_EV_DOWN && host->active_pointer_id >= 0) {
        host->grabbed = (req & LAXI_ANDROID_REQ_DRAGGING) != 0u;
        if (!host->grabbed) {
            host->sliding = false;
        }
    } else if (kind == LAXI_ANDROID_EV_BLUR || kind == LAXI_ANDROID_EV_UP ||
               kind == LAXI_ANDROID_EV_RESIZE || kind == LAXI_ANDROID_EV_SCROLL ||
               host->active_pointer_id < 0) {
        host->grabbed = false;
        host->sliding = false;
    }

    bool new_wants_keyboard = (req & LAXI_ANDROID_REQ_WANTS_KEYBOARD) != 0u;
    host->wants_keyboard = new_wants_keyboard;
    if (!new_wants_keyboard) {
        host->keyboard_dismissed = false;
        laxi_android_bump_keyboard_show_seq(host);
        if (!host->keyboard_open) {
            host->keyboard_retry_show = false;
        }
    } else if (kind == LAXI_ANDROID_EV_UP && host->window_focused &&
               !host->paused && !host->stopped && !host->keyboard_shown_in_tap &&
               !tap_was_sliding && host->keyboard_dismiss_seq == tap_dismiss_seq) {
        // Explicit non-drag, non-slide tap while an editor still wants the keyboard retries
        // showSoftInput so Back (or API 33+ predictive back / IME collapse buttons
        // that never deliver AKEYCODE_BACK) cannot permanently latch it shut.
        // Keep keyboard_open intact until sync runs so a deferred/re-entrant
        // blur, resize, or Back dismiss still observes it.
        host->keyboard_dismissed = false;
        host->keyboard_retry_show = true;
        laxi_android_bump_keyboard_show_seq(host);
    }
    if (kind == LAXI_ANDROID_EV_UP) {
        host->keyboard_shown_in_tap = false;
    }

    if (host->paused) {
        host->wants_frame = false;
        host->retry = false;
        (void)laxi_android_sync_keyboard(host);
        return !host->destroyed;
    }

    host->wants_frame = host->retry || ((req & LAXI_ANDROID_REQ_WANTS_FRAME) != 0u);
    if (host->wants_frame && !host->frame_posted) {
        laxi_android_schedule_frame(host);
        if (host->destroyed || host->stopped ||
            !host->configured || host->window_gen != wgen) {
            return !host->destroyed;
        }
        if (host->paused) {
            host->wants_frame = false;
            host->retry = false;
        }
    }

    (void)laxi_android_sync_keyboard(host);
    // LAXI_ANDROID_REQ_SNAPSHOT is fulfilled synchronously in onSaveInstanceState.
    return !host->destroyed;
}

static void laxi_android_on_frame_ns(int64_t frame_time_ns, void *data) {
    LaxiAndroidHost *host = laxi_android_host_from_token((uint64_t)(uintptr_t)data);
    if (host == NULL) return;
    laxi_android_pin(host);
    host->frame_posted = false;
    if (!host->configure_in_flight && !host->draining_retired && !host->trapped &&
        !host->event_in_flight && host->retired_head == NULL) {
        if (host->configure_pending && !host->stopped && !host->destroyed &&
            host->window != NULL && host->retired_head == NULL) {
            bool force = host->configure_force_resize;
            host->configure_pending = false;
            host->configure_force_resize = false;
            laxi_android_configure_window_pinned(host, force);
        }
        if (!host->paused && !host->stopped && !host->destroyed && !host->trapped &&
            host->configured && host->window != NULL && host->handle != 0uLL &&
            host->wants_frame && !host->event_in_flight &&
            !host->configure_in_flight && !host->draining_retired) {
            bool retry = host->retry;
            host->retry = false;
            uint32_t kind = retry ? LAXI_ANDROID_EV_RESIZE : LAXI_ANDROID_EV_TICK;
            int32_t w = laxi_android_fixed16_px((float)host->width_px, host->scale);
            int32_t h = laxi_android_fixed16_px((float)host->height_px, host->scale);
            (void)laxi_android_dispatch_pinned(
                host, kind, 0u, w, h, laxi_android_event_ns(frame_time_ns), NULL, 0, false);
        }
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_configure_window_pinned(LaxiAndroidHost *host, bool force_resize) {
    if (host == NULL) return;
    if (host->destroyed || host->window == NULL) {
        host->configured = false;
        host->wants_frame = false;
        host->retry = false;
        return;
    }
    if (host->trapped) {
        return;
    }
    if (host->stopped) {
        host->configure_pending = true;
        if (force_resize) host->configure_force_resize = true;
        return;
    }
    if (host->event_in_flight || host->configure_in_flight || host->draining_retired ||
        host->retired_head != NULL) {
        host->configure_pending = true;
        if (force_resize) host->configure_force_resize = true;
        return;
    }
    host->configure_in_flight = true;

    ANativeWindow *win = host->window;
    uint64_t wgen = host->window_gen;
    ANativeWindow_acquire(win);
    int32_t w_i = ANativeWindow_getWidth(win);
    int32_t h_i = ANativeWindow_getHeight(win);
    if (host->destroyed || host->window_gen != wgen || host->window != win) {
        goto done;
    }
    if (host->trapped) {
        host->configured = false;
        host->wants_frame = false;
        host->retry = false;
        host->configure_pending = false;
        host->configure_force_resize = false;
        goto done;
    }
    if (host->stopped) {
        host->configure_pending = true;
        if (force_resize) host->configure_force_resize = true;
        goto done;
    }
    if (w_i <= 0 || h_i <= 0) {
        host->configured = false;
        host->wants_frame = false;
        host->retry = false;
        goto done;
    }

    uint32_t w_px = (uint32_t)w_i;
    uint32_t h_px = (uint32_t)h_i;
    float scale = laxi_android_read_scale(host->config);

    if (host->handle == 0uLL) {
        uint8_t *ss = host->saved_state;
        size_t ss_len = host->saved_state_len;
        host->saved_state = NULL;
        host->saved_state_len = 0;
        uint64_t h = laxi_android_open(ss, ss_len);
        if (host->destroyed) {
            free(ss);
            if (h != 0uLL) {
                (void)laxi_android_close(h);
            }
            goto done;
        }
        if (h == 0uLL || laxi_last_trap_code() != 0) {
            const char *msg = laxi_last_trap_msg();
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Cannot open Laxi surface: %s",
                msg != NULL ? msg : "");
            if (h != 0uLL) {
                (void)laxi_android_close(h);
            }
            if (host->saved_state == NULL && ss != NULL) {
                host->saved_state = ss;
                host->saved_state_len = ss_len;
            } else {
                free(ss);
            }
            host->trapped = true;
            host->configured = false;
            host->wants_frame = false;
            host->retry = false;
            host->configure_pending = false;
            host->configure_force_resize = false;
            goto done;
        }
        free(ss);
        if (host->handle == 0uLL) {
            host->handle = h;
        } else {
            (void)laxi_android_close(h);
        }
        if (host->trapped) {
            host->configured = false;
            host->wants_frame = false;
            host->retry = false;
            host->configure_pending = false;
            host->configure_force_resize = false;
            goto done;
        }
        if (host->window_gen != wgen || host->window != win) {
            if (host->window != NULL) {
                host->configure_pending = true;
                host->configure_force_resize = true;
            }
            goto done;
        }
        if (host->stopped) {
            host->configure_pending = true;
            if (force_resize) host->configure_force_resize = true;
            goto done;
        }
    }

    LaxiAndroidRendererOps ops;
    bool has_ops = laxi_android_copy_renderer_ops(&ops) && ops.create != NULL;

    if (has_ops && host->renderer == NULL) {
        LaxiAndroidRetiredNode *node = (LaxiAndroidRetiredNode *)calloc(1, sizeof(*node));
        if (node == NULL) {
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Out of memory allocating Android renderer retirement node");
            host->configured = false;
            host->wants_frame = false;
            host->retry = false;
            goto done;
        }
        LaxiAndroidRenderer *r = ops.create(win, w_px, h_px, scale);
        if (host->destroyed || host->trapped || host->window_gen != wgen || host->window != win ||
            host->renderer != NULL) {
            if (r != NULL) {
                ANativeWindow_acquire(win);
                node->renderer = r;
                node->window = win;
                node->ops = ops;
                laxi_android_push_retired_node(host, node);
            } else {
                free(node);
            }
            if (host->trapped) {
                host->configured = false;
                host->wants_frame = false;
                host->retry = false;
                host->configure_pending = false;
                host->configure_force_resize = false;
            } else if (!host->destroyed && host->window != NULL && host->renderer == NULL) {
                host->configure_pending = true;
                host->configure_force_resize = true;
            }
            goto done;
        }
        if (r == NULL) {
            free(node);
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Cannot initialize Android renderer (%ux%u, scale=%.2f)",
                w_px,
                h_px,
                (double)scale);
            host->configured = false;
            host->wants_frame = false;
            host->retry = false;
            goto done;
        }
        ANativeWindow_acquire(win);
        node->renderer = r;
        node->window = win;
        node->ops = ops;
        if (ops.set_fonts) ops.set_fonts(r, &host->fonts);
        if (ops.set_images) ops.set_images(r, &host->images);
        host->renderer = r;
        host->renderer_ops = ops;
        host->renderer_retire_node = node;
        host->has_renderer = true;
    } else if (host->renderer != NULL) {
        if (!host->configured || host->width_px != w_px || host->height_px != h_px ||
            host->scale != scale || force_resize) {
            LaxiAndroidRenderer *r = host->renderer;
            LaxiAndroidRendererOps r_ops = host->renderer_ops;
            if (r_ops.resize != NULL) {
                r_ops.resize(r, w_px, h_px, scale);
            }
            if (host->destroyed) {
                goto done;
            }
            if (host->trapped) {
                host->configured = false;
                host->wants_frame = false;
                host->retry = false;
                host->configure_pending = false;
                host->configure_force_resize = false;
                goto done;
            }
            if (host->window_gen != wgen || host->window != win ||
                host->renderer != r) {
                if (host->window != NULL) {
                    host->configure_pending = true;
                    host->configure_force_resize = true;
                }
                goto done;
            }
        }
    }

    if (host->destroyed || host->trapped || host->window_gen != wgen || host->window != win ||
        (has_ops && host->renderer == NULL)) {
        host->configured = false;
        host->wants_frame = false;
        host->retry = false;
        if (host->trapped) {
            host->configure_pending = false;
            host->configure_force_resize = false;
        }
        goto done;
    }
    if (host->stopped) {
        host->configured = false;
        host->wants_frame = false;
        host->retry = false;
        host->configure_pending = true;
        host->configure_force_resize = true;
        goto done;
    }

    bool changed = !host->configured ||
                   host->width_px != w_px ||
                   host->height_px != h_px ||
                   host->scale != scale;
    if (!changed && !force_resize) {
        goto done;
    }

    host->width_px = w_px;
    host->height_px = h_px;
    host->scale = scale;
    host->configured = true;
    laxi_android_reset_pointer(host);
    host->configure_in_flight = false;
    if (!host->destroyed && !host->trapped && !host->stopped &&
        host->window_gen == wgen && host->window == win) {
        (void)laxi_android_dispatch_pinned(
            host,
            LAXI_ANDROID_EV_RESIZE,
            0u,
            laxi_android_fixed16_px((float)w_px, scale),
            laxi_android_fixed16_px((float)h_px, scale),
            laxi_android_mono_ns(),
            NULL,
            0,
            true);
    }
    ANativeWindow_release(win);
    return;

done:
    host->configure_in_flight = false;
    ANativeWindow_release(win);
}

// --- WindowHost ABI bridge (matching pkg/ui/ios/LaxiViewController.m) ---

LAXI_ANDROID_EXPORT uint64_t laxi_ui_font(
    uint64_t host, uint64_t face, const uint8_t *path, uint64_t len, uint64_t style) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (!s) return 0;
    jobject context = s->activity ? s->activity->clazz : s->fonts.context;
    bool ok = laxi_android_font_asset(&s->fonts, context, face, path, len, style);
    (void)laxi_android_unpin(s);
    return ok;
}

LAXI_ANDROID_EXPORT float laxi_ui_measure_text(
    uint64_t host,
    const uint8_t *text_ptr,
    uint64_t text_len,
    float size_pt,
    uint64_t weight,
    const uint8_t *family_ptr,
    uint64_t family_len) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return 0.0f;
    float width = 0.0f;
    if (s->has_renderer && s->renderer != NULL && s->renderer_ops.measure_text != NULL &&
        weight <= UINT32_MAX &&
        (text_len == 0uLL || text_ptr != NULL) &&
        (family_len == 0uLL || family_ptr != NULL)) {
        LaxiAndroidRenderer *r = s->renderer;
        LaxiAndroidRendererOps r_ops = s->renderer_ops;
        width = r_ops.measure_text(
            r, text_ptr, text_len, size_pt, (uint32_t)weight, family_ptr, family_len);
    }
    (void)laxi_android_unpin(s);
    return width;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_image(uint64_t host, uint64_t id,
    const uint8_t *rgba, uint64_t len, uint64_t w, uint64_t h) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (!s) return 0;
    uint32_t result = android_image_put(&s->images, id, rgba, len, w, h);
    (void)laxi_android_unpin(s);
    return result;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_image_release(uint64_t host, uint64_t id) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (!s) return 0;
    uint64_t result = android_image_release(&s->images, id);
    (void)laxi_android_unpin(s);
    return result;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_font_metrics(
    uint64_t host,
    float size_pt,
    uint64_t face,
    float *out_ptr,
    uint64_t out_len) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return 0uLL;
    uint64_t written = 0uLL;
    if (s->has_renderer && s->renderer != NULL && s->renderer_ops.font_metrics != NULL &&
        out_ptr != NULL && out_len >= 4uLL && face <= UINT32_MAX) {
        LaxiAndroidRenderer *r = s->renderer;
        LaxiAndroidRendererOps r_ops = s->renderer_ops;
        float m[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        if (r_ops.font_metrics(r, size_pt, (uint32_t)face, m)) {
            memcpy(out_ptr, m, sizeof(m));
            written = 4uLL;
        }
    }
    (void)laxi_android_unpin(s);
    return written;
}

// Return 0 so pkg/ui/field/offsets.laxi falls back to bidi_offsets over laxi_ui_measure_text.
LAXI_ANDROID_EXPORT uint64_t laxi_ui_field_offsets(
    uint64_t host,
    const uint8_t *text_ptr,
    uint64_t text_len,
    float size_pt,
    uint64_t face,
    const uint64_t *bytes_ptr,
    uint64_t bytes_len,
    float *out_ptr,
    uint64_t out_len) {
    (void)host; (void)text_ptr; (void)text_len; (void)size_pt; (void)face;
    (void)bytes_ptr; (void)bytes_len; (void)out_ptr; (void)out_len;
    return 0uLL;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_window_display(
    uint64_t host,
    DisplayMetrics *out_ptr,
    uint64_t out_len) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return 0uLL;
    uint64_t written = 0uLL;
    if (out_ptr != NULL && out_len >= 1uLL && s->configured &&
        !s->stopped && !s->trapped && isfinite(s->scale) && s->scale > 0.0f) {
        float w_dp = (float)s->width_px / s->scale;
        float h_dp = (float)s->height_px / s->scale;
        if (isfinite(w_dp) && isfinite(h_dp) && w_dp > 0.0f && h_dp > 0.0f) {
            DisplayMetrics dm;
            memset(&dm, 0, sizeof(dm));
            dm.frame = (laxi_f32x4){ 0.0f, 0.0f, w_dp, h_dp };
            dm.visible = dm.frame;
            dm.scale = s->scale;
            dm.flags = UI_DISPLAY_IS_PRIMARY | UI_DISPLAY_TOP_LEFT_ORIGIN;
            memcpy(out_ptr, &dm, sizeof(dm));
            written = 1uLL;
        }
    }
    (void)laxi_android_unpin(s);
    return written;
}

LAXI_ANDROID_EXPORT void laxi_android_set_wake_delay(uint64_t host, int64_t delay_ns) {
#ifdef LAXI_ANDROID_VIEW
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return;
    s->next_wake_delay_ns = delay_ns < -1 ? -1 : delay_ns;
    (void)laxi_android_unpin(s);
#else
    (void)host;
    (void)delay_ns;
#endif
}

LAXI_ANDROID_EXPORT void laxi_android_set_frame_rate(uint64_t host, uint32_t kind, uint32_t hz_milli) {
#ifdef LAXI_ANDROID_VIEW
    const uint32_t rate_auto = 0u;
    const uint32_t rate_fixed = 4u;
    const uint32_t max_milli_hz = 1000000u;
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return;
    if (kind > rate_fixed) {
        kind = rate_auto;
        hz_milli = 0u;
    } else if (kind == rate_fixed) {
        if (hz_milli == 0u) {
            kind = rate_auto;
        } else if (hz_milli > max_milli_hz) {
            hz_milli = max_milli_hz;
        }
    } else {
        hz_milli = 0u;
    }
    s->frame_rate_hint = (int64_t)(((uint64_t)hz_milli << 32) | (uint64_t)kind);
    (void)laxi_android_unpin(s);
#else
    (void)host;
    (void)kind;
    (void)hz_milli;
#endif
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_toggle_fullscreen(uint64_t host) {
    (void)host;
    return 0uLL;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_present_frame(
    uint64_t host,
    const QuadInst *quads_ptr,
    uint64_t quads_len,
    const TriInst *tris_ptr,
    uint64_t tris_len,
    const IconRun *icons_ptr,
    uint64_t icons_len,
    const TextRun *runs_ptr,
    uint64_t runs_len,
    const uint8_t *text_bytes_ptr,
    uint64_t text_bytes_len,
    const StrokeInst *strokes_ptr,
    uint64_t strokes_len,
    const ImageInst *images_ptr,
    uint64_t images_len,
    const ClipRect *clips_ptr,
    uint64_t clips_len,
    uint64_t flags,
    uint64_t sidebar_w_milli) {
    LaxiAndroidHost *s = laxi_android_borrow_lookup_pinned(host);
    if (s == NULL) return 0uLL;
    uint64_t us = 0uLL;
    const uint64_t known_flags =
        1uLL | 6uLL | (uint64_t)UI_PRESENT_OFFSCREEN | (uint64_t)UI_PRESENT_SYNC_TX;
    if ((flags & ~known_flags) != 0uLL || sidebar_w_milli != 0uLL) goto done;
    if ((quads_len | tris_len | icons_len | runs_len | strokes_len | images_len | clips_len) >
        UINT32_MAX) {
        goto done;
    }
    if ((quads_len > 0uLL && quads_ptr == NULL) ||
        (tris_len > 0uLL && tris_ptr == NULL) ||
        (icons_len > 0uLL && icons_ptr == NULL) ||
        (runs_len > 0uLL && runs_ptr == NULL) ||
        (text_bytes_len > 0uLL && text_bytes_ptr == NULL) ||
        (strokes_len > 0uLL && strokes_ptr == NULL) ||
        (images_len > 0uLL && images_ptr == NULL) ||
        (clips_len > 0uLL && clips_ptr == NULL)) {
        goto done;
    }
    if (!s->has_renderer || s->renderer == NULL || s->renderer_ops.present == NULL ||
        s->stopped || s->trapped || !s->configured) {
        goto done;
    }

    uint64_t wgen = s->window_gen;
    LaxiAndroidRenderer *r = s->renderer;
    LaxiAndroidRendererOps r_ops = s->renderer_ops;
    bool offscreen = (flags & (uint64_t)UI_PRESENT_OFFSCREEN) != 0uLL;
    uint64_t dropped_before = 0uLL;
    if (r_ops.dropped_frames != NULL) {
        dropped_before = r_ops.dropped_frames(r);
        if (s->destroyed || s->stopped || s->trapped || !s->configured ||
            s->window_gen != wgen || s->renderer != r) {
            goto done;
        }
    }
#ifdef LAXI_ANDROID_VIEW
    if (s->view_env && !s->surface_live) goto done;
    JNIEnv *env = s->view_env;
    if (s->surface_live) {
        if ((*env)->MonitorEnter(env, s->surface_live) != JNI_OK) goto done;
        jboolean live = JNI_FALSE;
        (*env)->GetBooleanArrayRegion(env, s->surface_live, 0, 1, &live);
        // LaxiView clears BUSY after the enclosing tick returns.
        if (live) (*env)->SetBooleanArrayRegion(env, s->surface_live, 1, 1, &live);
        (*env)->MonitorExit(env, s->surface_live);
        if (!live) goto done;
    }
#endif
    us = r_ops.present(
        r,
        quads_ptr,
        (uint32_t)quads_len,
        tris_ptr,
        (uint32_t)tris_len,
        icons_ptr,
        (uint32_t)icons_len,
        runs_ptr,
        (uint32_t)runs_len,
        text_bytes_ptr,
        text_bytes_len,
        strokes_ptr,
        (uint32_t)strokes_len,
        images_ptr,
        (uint32_t)images_len,
        clips_ptr,
        (uint32_t)clips_len,
        offscreen);
#ifdef LAXI_ANDROID_VIEW
    if (us > 0uLL && !offscreen) s->view_presented = true;
#endif
    if (!s->destroyed && !s->stopped && !s->trapped && s->configured &&
        s->window_gen == wgen && s->renderer == r &&
        r_ops.dropped_frames != NULL) {
        uint64_t dropped_after = r_ops.dropped_frames(r);
        if (!s->destroyed && !s->stopped && !s->trapped && s->configured &&
            s->window_gen == wgen && s->renderer == r) {
            s->retry = dropped_after != dropped_before;
        }
    }

done:
    (void)laxi_android_unpin(s);
    return us;
}

LAXI_ANDROID_EXPORT uint64_t laxi_ui_a11y_update(
    uint64_t host,
    const A11yNode *nodes_ptr,
    uint64_t nodes_len,
    const uint64_t *removed_ptr,
    uint64_t removed_len,
    const uint8_t *text_bytes_ptr,
    uint64_t text_bytes_len,
    uint64_t focus_id,
    uint64_t focus_changed) {
    (void)host;
    (void)nodes_ptr;
    (void)nodes_len;
    (void)removed_ptr;
    (void)removed_len;
    (void)text_bytes_ptr;
    (void)text_bytes_len;
    (void)focus_id;
    (void)focus_changed;
    return 0uLL;
}

// --- Input translation ---

static bool laxi_android_find_pointer(
    const AInputEvent *ev, size_t count, int32_t pointer_id, size_t *idx_out) {
    for (size_t i = 0; i < count; i++) {
        if (AMotionEvent_getPointerId(ev, i) == pointer_id) {
            *idx_out = i;
            return true;
        }
    }
    return false;
}

static LaxiAndroidHost *laxi_android_input_valid(
    uint64_t token, AInputQueue *queue, uint64_t qgen) {
    LaxiAndroidHost *host = laxi_android_host_from_token(token);
    if (host == NULL || host->destroyed ||
        host->input_queue != queue || host->input_queue_gen != qgen) {
        return NULL;
    }
    return host;
}

static bool laxi_android_track_touch(
    LaxiAndroidHost *host,
    uint64_t token,
    AInputQueue *queue,
    uint64_t qgen,
    float x_dp,
    float y_dp,
    uint64_t now_ns,
    bool emit_move) {
    if (!isfinite(x_dp) || !isfinite(y_dp)) return true;
    int32_t ptr_id = host->active_pointer_id;
    uint64_t wgen = host->window_gen;
    float dx_dp = x_dp - host->origin_x_dp;
    float dy_dp = y_dp - host->origin_y_dp;
    if (!host->dragging && !host->sliding &&
        hypotf(dx_dp, dy_dp) > LAXI_ANDROID_DRAG_SLOP_DP) {
        // A sideways drag on a grabbed View.on_drag control belongs to the control;
        // a vertical drag (or any drag on a non-draggable control) scrolls the list.
        if (host->grabbed && fabsf(dx_dp) > fabsf(dy_dp)) {
            host->sliding = true;
        } else {
            host->dragging = true;
            host->grabbed = false;
            if (!laxi_android_dispatch_pinned(
                    host,
                    LAXI_ANDROID_EV_BLUR,
                    0u,
                    laxi_android_fixed16_dp(host->origin_x_dp),
                    laxi_android_fixed16_dp(host->origin_y_dp),
                    now_ns,
                    NULL,
                    0,
                    false)) {
                return false;
            }
            if (laxi_android_input_valid(token, queue, qgen) == NULL ||
                host->active_pointer_id != ptr_id || host->window_gen != wgen) {
                return false;
            }
        }
    }
    if (host->dragging) {
        // EV_SCROLL uses content-motion sign (+b moves content down, matching LaxiViewController.m).
        int32_t dy = laxi_android_fixed16_dp(y_dp - host->previous_y_dp);
        host->previous_y_dp = y_dp;
        if (dy != 0) {
            if (!laxi_android_dispatch_pinned(
                    host, LAXI_ANDROID_EV_SCROLL, 0u, 0, dy, now_ns, NULL, 0, false)) {
                return false;
            }
        }
    } else if (emit_move) {
        if (laxi_android_input_valid(token, queue, qgen) == NULL ||
            host->active_pointer_id != ptr_id || host->window_gen != wgen) {
            return false;
        }
        if (!laxi_android_dispatch_pinned(
                host,
                LAXI_ANDROID_EV_MOVE,
                0u,
                laxi_android_fixed16_dp(x_dp),
                laxi_android_fixed16_dp(y_dp),
                now_ns,
                NULL,
                0,
                false)) {
            return false;
        }
    }
    return true;
}

static int laxi_android_handle_scroll(
    LaxiAndroidHost *host,
    uint64_t token,
    AInputQueue *queue,
    uint64_t qgen,
    const AInputEvent *ev,
    float scale,
    uint64_t now_ns) {
    float x_dp = AMotionEvent_getX(ev, 0) / scale;
    float y_dp = AMotionEvent_getY(ev, 0) / scale;
    float h = AMotionEvent_getAxisValue(ev, AMOTION_EVENT_AXIS_HSCROLL, 0);
    float v = AMotionEvent_getAxisValue(ev, AMOTION_EVENT_AXIS_VSCROLL, 0);
    uint64_t wgen = host->window_gen;
    if (!laxi_android_dispatch_pinned(
            host,
            LAXI_ANDROID_EV_MOVE,
            0u,
            laxi_android_fixed16_dp(x_dp),
            laxi_android_fixed16_dp(y_dp),
            now_ns,
            NULL,
            0,
            false)) {
        return 1;
    }
    if (laxi_android_input_valid(token, queue, qgen) == NULL ||
        !host->configured || host->window_gen != wgen) {
        return 1;
    }
    // Android reports VSCROLL +1 up / -1 down and HSCROLL +1 right / -1 left.
    // EV_SCROLL uses content-motion sign (+a content right, +b content down).
    int32_t a = laxi_android_fixed16_dp((isfinite(h) ? -h : 0.0f) * LAXI_ANDROID_WHEEL_NOTCH_DP);
    int32_t b = laxi_android_fixed16_dp((isfinite(v) ? v : 0.0f) * LAXI_ANDROID_WHEEL_NOTCH_DP);
    if (a != 0 || b != 0) {
        (void)laxi_android_dispatch_pinned(
            host, LAXI_ANDROID_EV_SCROLL, 0u, a, b, now_ns, NULL, 0, false);
    }
    return 1;
}

static int laxi_android_handle_motion(
    LaxiAndroidHost *host,
    uint64_t token,
    AInputQueue *queue,
    uint64_t qgen,
    const AInputEvent *ev) {
    int32_t raw_action = AMotionEvent_getAction(ev);
    int32_t action = raw_action & AMOTION_EVENT_ACTION_MASK;
    size_t count = AMotionEvent_getPointerCount(ev);
    uint64_t now_ns = laxi_android_event_ns(AMotionEvent_getEventTime(ev));
    float scale = host->scale > 0.0f ? host->scale : 1.0f;

    switch (action) {
        case AMOTION_EVENT_ACTION_DOWN: {
            if (count == 0) return 0;
            float x_dp = AMotionEvent_getX(ev, 0) / scale;
            float y_dp = AMotionEvent_getY(ev, 0) / scale;
            host->active_pointer_id = AMotionEvent_getPointerId(ev, 0);
            host->origin_x_dp = x_dp;
            host->origin_y_dp = y_dp;
            host->previous_y_dp = y_dp;
            host->dragging = false;
            host->grabbed = false;
            host->sliding = false;
            host->keyboard_shown_in_tap = false;
            host->tap_keyboard_dismiss_seq = host->keyboard_dismiss_seq;
            if (!laxi_android_dispatch_pinned(
                    host,
                    LAXI_ANDROID_EV_DOWN,
                    0u,
                    laxi_android_fixed16_dp(x_dp),
                    laxi_android_fixed16_dp(y_dp),
                    now_ns,
                    NULL,
                    0,
                    false)) {
                return 1;
            }
            return 1;
        }
        case AMOTION_EVENT_ACTION_MOVE: {
            int32_t ptr_id = host->active_pointer_id;
            if (ptr_id < 0) return 0;
            size_t idx = 0;
            if (!laxi_android_find_pointer(ev, count, ptr_id, &idx)) return 0;
            float x_dp = AMotionEvent_getX(ev, idx) / scale;
            float y_dp = AMotionEvent_getY(ev, idx) / scale;
            (void)laxi_android_track_touch(host, token, queue, qgen, x_dp, y_dp, now_ns, true);
            return 1;
        }
        case AMOTION_EVENT_ACTION_UP:
        case AMOTION_EVENT_ACTION_POINTER_UP: {
            size_t idx = (size_t)((raw_action & AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >>
                                  AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT);
            if (idx >= count) {
                if (action == AMOTION_EVENT_ACTION_UP) laxi_android_reset_pointer(host);
                return 0;
            }
            int32_t ptr_id = host->active_pointer_id;
            if (ptr_id < 0 || AMotionEvent_getPointerId(ev, idx) != ptr_id) {
                if (action == AMOTION_EVENT_ACTION_UP) laxi_android_reset_pointer(host);
                return 0;
            }
            if ((AMotionEvent_getFlags(ev) & AMOTION_EVENT_FLAG_CANCELED) != 0) {
                int32_t ox = laxi_android_fixed16_dp(host->origin_x_dp);
                int32_t oy = laxi_android_fixed16_dp(host->origin_y_dp);
                laxi_android_reset_pointer(host);
                if (!laxi_android_dispatch_pinned(
                        host, LAXI_ANDROID_EV_BLUR, 0u, ox, oy, now_ns, NULL, 0, false)) {
                    return 1;
                }
                return 1;
            }
            uint64_t wgen = host->window_gen;
            float x_dp = AMotionEvent_getX(ev, idx) / scale;
            float y_dp = AMotionEvent_getY(ev, idx) / scale;
            if (!laxi_android_track_touch(host, token, queue, qgen, x_dp, y_dp, now_ns, false)) {
                return 1;
            }
            if (laxi_android_input_valid(token, queue, qgen) == NULL ||
                host->active_pointer_id != ptr_id || host->window_gen != wgen) {
                return 1;
            }
            bool was_dragging = host->dragging;
            bool was_sliding = host->sliding;
            laxi_android_reset_pointer(host);
            if (!was_dragging) {
                host->tap_was_sliding = was_sliding;
                if (!laxi_android_dispatch_pinned(
                        host,
                        LAXI_ANDROID_EV_UP,
                        0u,
                        laxi_android_fixed16_dp(x_dp),
                        laxi_android_fixed16_dp(y_dp),
                        now_ns,
                        NULL,
                        0,
                        false)) {
                    return 1;
                }
                host->tap_was_sliding = false;
            }
            return 1;
        }
        case AMOTION_EVENT_ACTION_CANCEL: {
            int32_t ox = laxi_android_fixed16_dp(host->origin_x_dp);
            int32_t oy = laxi_android_fixed16_dp(host->origin_y_dp);
            laxi_android_reset_pointer(host);
            if (!laxi_android_dispatch_pinned(
                    host, LAXI_ANDROID_EV_BLUR, 0u, ox, oy, now_ns, NULL, 0, false)) {
                return 1;
            }
            return 1;
        }
        case AMOTION_EVENT_ACTION_SCROLL: {
            if (count == 0) return 0;
            return laxi_android_handle_scroll(host, token, queue, qgen, ev, scale, now_ns);
        }
        case AMOTION_EVENT_ACTION_HOVER_MOVE: {
            if (host->active_pointer_id >= 0 || count == 0) return 0;
            float x_dp = AMotionEvent_getX(ev, 0) / scale;
            float y_dp = AMotionEvent_getY(ev, 0) / scale;
            if (!laxi_android_dispatch_pinned(
                    host,
                    LAXI_ANDROID_EV_MOVE,
                    0u,
                    laxi_android_fixed16_dp(x_dp),
                    laxi_android_fixed16_dp(y_dp),
                    now_ns,
                    NULL,
                    0,
                    false)) {
                return 1;
            }
            return 1;
        }
        case AMOTION_EVENT_ACTION_HOVER_EXIT: {
            if (host->active_pointer_id >= 0) return 0;
            if (!laxi_android_dispatch_pinned(
                    host, LAXI_ANDROID_EV_MOVE, 0u, -16, -16, now_ns, NULL, 0, false)) {
                return 1;
            }
            return 1;
        }
        default:
            return 0;
    }
}

static uint32_t laxi_android_map_mods(int32_t meta);

// Android character key codes name the unshifted key. Keep this mapping ahead of the named-key
// switch so ordinary text, shortcut chords, and releases all share one lowercase base key.
static int32_t laxi_android_base_character(int32_t key_code) {
    if (key_code >= AKEYCODE_A && key_code <= AKEYCODE_Z) {
        return 'a' + (key_code - AKEYCODE_A);
    }
    if (key_code >= AKEYCODE_0 && key_code <= AKEYCODE_9) {
        return '0' + (key_code - AKEYCODE_0);
    }
    switch (key_code) {
        case AKEYCODE_SPACE:         return UI_KEY_SPACE;
        case AKEYCODE_GRAVE:         return '`';
        case AKEYCODE_MINUS:         return '-';
        case AKEYCODE_EQUALS:        return '=';
        case AKEYCODE_LEFT_BRACKET:  return '[';
        case AKEYCODE_RIGHT_BRACKET: return ']';
        case AKEYCODE_BACKSLASH:     return '\\';
        case AKEYCODE_SEMICOLON:     return ';';
        case AKEYCODE_APOSTROPHE:    return '\'';
        case AKEYCODE_SLASH:         return '/';
        case AKEYCODE_COMMA:         return ',';
        case AKEYCODE_PERIOD:        return '.';
        case AKEYCODE_AT:            return '@';
        case AKEYCODE_PLUS:          return '+';
        case AKEYCODE_STAR:          return '*';
        case AKEYCODE_POUND:         return '#';
        default:                     return 0;
    }
}

static int32_t laxi_android_text_character(int32_t key_code, int32_t meta, int32_t base) {
    bool shifted = (meta & AMETA_SHIFT_ON) != 0;
    if (key_code >= AKEYCODE_A && key_code <= AKEYCODE_Z) {
        bool caps = (meta & AMETA_CAPS_LOCK_ON) != 0;
        return shifted != caps ? base - ('a' - 'A') : base;
    }
    if (!shifted) return base;
    if (key_code >= AKEYCODE_0 && key_code <= AKEYCODE_9) {
        static const char shifted_digits[] = ")!@#$%^&*(";
        return shifted_digits[key_code - AKEYCODE_0];
    }
    switch (base) {
        case '`':  return '~';
        case '-':   return '_';
        case '=':   return '+';
        case '[':   return '{';
        case ']':   return '}';
        case '\\': return '|';
        case ';':   return ':';
        case '\'': return '"';
        case '/':   return '?';
        case ',':   return '<';
        case '.':   return '>';
        default:    return base;
    }
}

static int laxi_android_handle_character_key(
    LaxiAndroidHost *host, const AInputEvent *ev, uint32_t kind, int32_t base) {
    int32_t key_code = AKeyEvent_getKeyCode(ev);
    int32_t meta = AKeyEvent_getMetaState(ev);
    uint32_t mods = laxi_android_map_mods(meta);
    if (kind == LAXI_ANDROID_EV_KEY && AKeyEvent_getRepeatCount(ev) > 0) {
        mods |= UI_MOD_REPEAT;
    }
    int32_t scan_code = AKeyEvent_getScanCode(ev);
    uint64_t now_ns = laxi_android_event_ns(AKeyEvent_getEventTime(ev));

    // Space is a named key on every host. Other Ctrl/Meta/Alt chords are shortcuts, never text;
    // their key is the lowercase unshifted character even when Shift is held.
    bool shortcut = (mods & (UI_MOD_CMD | UI_MOD_CTRL | UI_MOD_OPT)) != 0u;
    if (kind == LAXI_ANDROID_EV_KEY_UP || base == UI_KEY_SPACE || shortcut) {
        (void)laxi_android_dispatch_pinned(
            host, kind, mods, base, scan_code, now_ns, NULL, 0, false);
    } else {
        int32_t ch = laxi_android_text_character(key_code, meta, base);
        (void)laxi_android_dispatch_pinned(
            host, LAXI_ANDROID_EV_TEXT, mods, 0, ch, now_ns, NULL, 0, false);
    }
    return 1;
}

static uint32_t laxi_android_map_mods(int32_t meta) {
    uint32_t mods = 0u;
    // Match pkg/ui/window/core.laxi (Ctrl -> UI_MOD_CMD, Meta -> UI_MOD_CTRL on non-Apple hosts).
    if ((meta & AMETA_CTRL_ON) != 0)  mods |= UI_MOD_CMD;
    if ((meta & AMETA_SHIFT_ON) != 0) mods |= UI_MOD_SHIFT;
    if ((meta & AMETA_ALT_ON) != 0)   mods |= UI_MOD_OPT;
    if ((meta & AMETA_META_ON) != 0)  mods |= UI_MOD_CTRL;
    return mods;
}

static void laxi_android_dispatch_key(
    LaxiAndroidHost *host, const AInputEvent *ev, uint32_t kind, int32_t wire_key) {
    uint32_t mods = laxi_android_map_mods(AKeyEvent_getMetaState(ev));
    if (kind == LAXI_ANDROID_EV_KEY && AKeyEvent_getRepeatCount(ev) > 0) {
        mods |= UI_MOD_REPEAT;
    }
    int32_t scan_code = AKeyEvent_getScanCode(ev);
    uint64_t now_ns = laxi_android_event_ns(AKeyEvent_getEventTime(ev));
    (void)laxi_android_dispatch_pinned(
        host, kind, mods, wire_key, scan_code, now_ns, NULL, 0, false);
}

// Back reaches the app as Escape on the first DOWN, and that reply settles the whole press:
// Android goes back on an UP whose DOWN it also got, so DOWN, repeats and UP finish alike.
// `deliver` is false when the host cannot dispatch; a new press is then left to Android.
static int laxi_android_handle_back(LaxiAndroidHost *host, const AInputEvent *ev, bool deliver) {
    int32_t action = AKeyEvent_getAction(ev);
    if (action == AKEY_EVENT_ACTION_DOWN) {
        if (AKeyEvent_getRepeatCount(ev) == 0) {
            uint64_t qgen = host->input_queue_gen;
            host->key_handled = false;
            host->back_captured = false;
            if (deliver) {
                laxi_android_dispatch_key(host, ev, LAXI_ANDROID_EV_KEY, UI_KEY_ESCAPE);
            }
            if (host->input_queue != NULL && host->input_queue_gen == qgen && !host->trapped) {
                host->back_captured = host->key_handled;
            }
        }
        return host->back_captured ? 1 : 0;
    }
    if (action != AKEY_EVENT_ACTION_UP) return 0;
    if (host->back_captured) {
        host->back_captured = false;
        if (deliver) {
            laxi_android_dispatch_key(host, ev, LAXI_ANDROID_EV_KEY_UP, UI_KEY_ESCAPE);
        }
        return 1;
    }
    // System Back may dismiss the IME while focus remains (API 33+ predictive
    // back and the IME collapse button bypass AInputQueue without a JNI
    // WindowInsets.Type.ime() observer, and are recovered by tapping the editor).
    if ((AKeyEvent_getFlags(ev) & AKEY_EVENT_FLAG_CANCELED) == 0) {
        laxi_android_note_back_dismiss(host);
    }
    return 0;
}

static int laxi_android_handle_key(LaxiAndroidHost *host, const AInputEvent *ev) {
    int32_t action = AKeyEvent_getAction(ev);
    uint32_t kind = 0u;
    if (action == AKEY_EVENT_ACTION_DOWN) {
        kind = LAXI_ANDROID_EV_KEY;
    } else if (action == AKEY_EVENT_ACTION_UP) {
        kind = LAXI_ANDROID_EV_KEY_UP;
    } else {
        return 0;
    }

    int32_t key_code = AKeyEvent_getKeyCode(ev);
    int32_t base = laxi_android_base_character(key_code);
    if (base != 0) {
        return laxi_android_handle_character_key(host, ev, kind, base);
    }

    int32_t wire_key = 0;
    switch (key_code) {
        case AKEYCODE_ENTER:
        case AKEYCODE_NUMPAD_ENTER:
        case AKEYCODE_DPAD_CENTER:
        case AKEYCODE_BUTTON_A:     wire_key = UI_KEY_ENTER; break;
        case AKEYCODE_TAB:          wire_key = UI_KEY_TAB; break;
        case AKEYCODE_ESCAPE:       wire_key = UI_KEY_ESCAPE; break;
        case AKEYCODE_DEL:          wire_key = UI_KEY_BACKSPACE; break;
        case AKEYCODE_DPAD_UP:      wire_key = UI_KEY_UP; break;
        case AKEYCODE_DPAD_DOWN:    wire_key = UI_KEY_DOWN; break;
        case AKEYCODE_DPAD_LEFT:    wire_key = UI_KEY_LEFT; break;
        case AKEYCODE_DPAD_RIGHT:   wire_key = UI_KEY_RIGHT; break;
        case AKEYCODE_BACK:         return laxi_android_handle_back(host, ev, true);
        default:
            // Leave system keys (Home, Volume, etc.) unhandled for Android.
            return 0;
    }

    laxi_android_dispatch_key(host, ev, kind, wire_key);
    return 1;
}

static int laxi_android_handle_input_pinned(
    LaxiAndroidHost *host,
    uint64_t token,
    AInputQueue *queue,
    uint64_t qgen,
    const AInputEvent *ev) {
    int32_t type = AInputEvent_getType(ev);
    if (type == AINPUT_EVENT_TYPE_MOTION) {
        return laxi_android_handle_motion(host, token, queue, qgen, ev);
    }
    if (type == AINPUT_EVENT_TYPE_KEY) {
        return laxi_android_handle_key(host, ev);
    }
    return 0;
}

static int laxi_android_on_input(int fd, int events, void *data) {
    (void)fd;
    (void)events;
    uint64_t token = (uint64_t)(uintptr_t)data;
    LaxiAndroidHost *host = laxi_android_host_from_token(token);
    if (host == NULL || host->destroyed || host->input_queue == NULL) return 0;

    AInputQueue *queue = host->input_queue;
    uint64_t qgen = host->input_queue_gen;
    AInputEvent *ev = NULL;
    while (AInputQueue_getEvent(queue, &ev) >= 0) {
        host = laxi_android_input_valid(token, queue, qgen);
        if (host == NULL) return 0;
        if (ev == NULL) continue;

        bool is_back = AInputEvent_getType(ev) == AINPUT_EVENT_TYPE_KEY &&
                       AKeyEvent_getKeyCode(ev) == AKEYCODE_BACK;
        bool is_back_up = is_back &&
                          AKeyEvent_getAction(ev) == AKEY_EVENT_ACTION_UP &&
                          (AKeyEvent_getFlags(ev) & AKEY_EVENT_FLAG_CANCELED) == 0;

        int32_t pre = AInputQueue_preDispatchEvent(queue, ev);
        host = laxi_android_input_valid(token, queue, qgen);
        if (host == NULL) return 0;
        if (pre != 0) {
            if (is_back_up && !host->back_captured) {
                laxi_android_note_back_dismiss(host);
            }
            ev = NULL;
            continue;
        }

        if (host->paused || host->stopped || host->trapped ||
            host->event_in_flight || host->configure_in_flight ||
            host->draining_retired || !host->configured ||
            host->pending_input_event != NULL) {
            int back_handled = is_back ? laxi_android_handle_back(host, ev, false) : 0;
            AInputQueue_finishEvent(queue, ev, back_handled);
            ev = NULL;
            if (laxi_android_input_valid(token, queue, qgen) == NULL) return 0;
            continue;
        }

        host->pending_input_event = ev;
        laxi_android_pin(host);
        int handled = laxi_android_handle_input_pinned(host, token, queue, qgen, ev);
        bool alive = laxi_android_unpin(host);
        if (!alive) return 0;
        host = laxi_android_input_valid(token, queue, qgen);
        if (host == NULL) return 0;

        if (host->pending_input_event == ev) {
            host->pending_input_event = NULL;
            AInputQueue_finishEvent(queue, ev, handled);
        }
        ev = NULL;
        if (laxi_android_input_valid(token, queue, qgen) == NULL) return 0;
    }
    return 1;
}

// --- ANativeActivity lifecycle callbacks ---

static void laxi_android_finish_pending_input(LaxiAndroidHost *host, AInputQueue *queue) {
    if (host != NULL && queue != NULL && host->pending_input_event != NULL) {
        AInputEvent *pev = host->pending_input_event;
        host->pending_input_event = NULL;
        AInputQueue_finishEvent(queue, pev, 0);
    }
}

static LaxiAndroidHost *laxi_android_host(ANativeActivity *activity) {
    return activity != NULL ? (LaxiAndroidHost *)activity->instance : NULL;
}

static void laxi_android_on_start(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    host->stopped = false;
    if (host->window != NULL) {
        bool force = host->configure_pending && host->configure_force_resize;
        host->configure_pending = false;
        host->configure_force_resize = false;
        laxi_android_configure_window_pinned(host, force);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_resume(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    bool was_paused = host->paused;
    host->paused = false;
    if (was_paused) {
        laxi_android_bump_keyboard_show_seq(host);
    }
    if (!host->stopped && host->window != NULL) {
        laxi_android_configure_window_pinned(host, true);
    }
    (void)laxi_android_sync_keyboard(host);
    (void)laxi_android_unpin(host);
}

static void *laxi_android_on_save_instance_state(ANativeActivity *activity, size_t *out_size) {
    if (out_size != NULL) *out_size = 0;
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || out_size == NULL ||
        pthread_equal(host->ui_thread, pthread_self()) == 0) {
        return NULL;
    }
    laxi_android_pin(host);
    void *result = NULL;
    if (host->destroyed || host->event_in_flight) {
        goto done;
    }
    if (host->handle == 0uLL) {
        if (host->saved_state == NULL || host->saved_state_len == 0) {
            goto done;
        }
        if (host->saved_state_len > LAXI_ANDROID_MAX_SNAPSHOT_BYTES) {
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Saved state exceeds snapshot limit (%zu > %u bytes)",
                host->saved_state_len,
                LAXI_ANDROID_MAX_SNAPSHOT_BYTES);
            goto done;
        }
        uint8_t *copy = (uint8_t *)malloc(host->saved_state_len);
        if (copy == NULL) {
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Out of memory copying saved state (%zu bytes)",
                host->saved_state_len);
            goto done;
        }
        memcpy(copy, host->saved_state, host->saved_state_len);
        *out_size = host->saved_state_len;
        result = copy;
        goto done;
    }
    if (host->trapped) {
        goto done;
    }
    uint64_t h = host->handle;
    uint64_t n = laxi_android_snapshot(h, NULL, 0);
    if (host->destroyed || host->trapped || host->handle != h) {
        goto done;
    }
    if (laxi_last_trap_code() != 0) {
        const char *msg = laxi_last_trap_msg();
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Snapshot size query failed: %s",
            msg != NULL ? msg : "");
        goto done;
    }
    if (n == 0uLL) {
        goto done;
    }
    if (n > LAXI_ANDROID_MAX_SNAPSHOT_BYTES) {
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Snapshot exceeds Binder limit (%llu > %u bytes); store larger state externally",
            (unsigned long long)n,
            LAXI_ANDROID_MAX_SNAPSHOT_BYTES);
        goto done;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)n);
    if (buf == NULL) {
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Out of memory allocating snapshot (%llu bytes)",
            (unsigned long long)n);
        goto done;
    }
    uint64_t got = laxi_android_snapshot(h, buf, (size_t)n);
    if (host->destroyed || host->trapped || host->handle != h) {
        free(buf);
        goto done;
    }
    if (laxi_last_trap_code() != 0) {
        const char *msg = laxi_last_trap_msg();
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Snapshot serialization failed: %s",
            msg != NULL ? msg : "");
        free(buf);
        goto done;
    }
    if (got != n) {
        __android_log_print(
            ANDROID_LOG_ERROR,
            LAXI_ANDROID_LOG_TAG,
            "Snapshot size mismatch (got %llu bytes, expected %llu)",
            (unsigned long long)got,
            (unsigned long long)n);
        free(buf);
        goto done;
    }
    *out_size = (size_t)got;
    result = buf;
done:
    (void)laxi_android_unpin(host);
    return result;
}

static void laxi_android_on_pause(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    host->paused = true;
    host->wants_frame = false;
    host->retry = false;
    host->keyboard_open = false;
    host->keyboard_dismissed = false;
    host->keyboard_shown_in_tap = false;
    host->keyboard_retry_show = false;
    host->keyboard_reset_seq++;
    laxi_android_bump_keyboard_show_seq(host);
    laxi_android_reset_pointer(host);
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_stop(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    host->stopped = true;
    host->wants_frame = false;
    host->retry = false;
    host->blur_pending = false;
    host->window_focused = false;
    host->wants_keyboard = false;
    host->keyboard_open = false;
    host->keyboard_dismissed = false;
    host->keyboard_shown_in_tap = false;
    host->keyboard_retry_show = false;
    host->keyboard_reset_seq++;
    laxi_android_bump_keyboard_show_seq(host);
    laxi_android_reset_pointer(host);
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_destroy(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL) return;
    laxi_android_pin(host);
    activity->instance = NULL;
    laxi_android_fonts_close(&host->fonts, activity->env);
    host->activity = NULL;
    laxi_android_slot_release(host->frame_token);
    host->frame_token = 0uLL;
    laxi_android_borrow_purge_host(host);
    host->destroyed = true;
    host->destroy_pending = true;
    host->stopped = true;
    host->paused = true;
    host->wants_frame = false;
    host->retry = false;
    host->configured = false;
    host->configure_pending = false;
    host->configure_force_resize = false;
    host->blur_pending = false;
    host->window_focused = false;
    host->wants_keyboard = false;
    host->keyboard_open = false;
    host->keyboard_dismissed = false;
    host->keyboard_shown_in_tap = false;
    host->keyboard_retry_show = false;
    host->keyboard_reset_seq++;
    laxi_android_bump_keyboard_show_seq(host);
    ANativeWindow *old_win = host->window;
    host->window = NULL;
    laxi_android_next_gen(&host->window_gen);
    laxi_android_reset_pointer(host);
    laxi_android_retire_renderer(host);
    if (old_win != NULL) {
        ANativeWindow_release(old_win);
    }
    AInputQueue *queue = host->input_queue;
    host->back_captured = false;
    if (queue != NULL) {
        host->input_queue = NULL;
        laxi_android_next_gen(&host->input_queue_gen);
        laxi_android_finish_pending_input(host, queue);
        AInputQueue_detachLooper(queue);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_window_focus_changed(ANativeActivity *activity, int has_focus) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    if (has_focus == 0) {
        host->window_focused = false;
        host->keyboard_dismissed = false;
        host->keyboard_retry_show = false;
        host->keyboard_reset_seq++;
        laxi_android_bump_keyboard_show_seq(host);
        host->keyboard_shown_in_tap = false;
        laxi_android_reset_pointer(host);
        if (host->event_in_flight || host->configure_in_flight || host->draining_retired) {
            host->blur_pending = true;
        } else {
            host->blur_pending = false;
            (void)laxi_android_dispatch_pinned(
                host, LAXI_ANDROID_EV_BLUR, 0u, 0, 0, laxi_android_mono_ns(), NULL, 0, true);
        }
    } else {
        bool was_focused = host->window_focused;
        host->window_focused = true;
        host->blur_pending = false;
        if (!was_focused) {
            host->keyboard_dismissed = false;
            laxi_android_bump_keyboard_show_seq(host);
            if (host->keyboard_open) {
                host->keyboard_retry_show = true;
            }
        }
        (void)laxi_android_dispatch_pinned(
            host, LAXI_ANDROID_EV_FOCUS, 0u, 0, 0, laxi_android_mono_ns(), NULL, 0, false);
        (void)laxi_android_sync_keyboard(host);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_native_window_created(ANativeActivity *activity, ANativeWindow *window) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed || window == NULL) return;
    laxi_android_pin(host);
    ANativeWindow *old_win = host->window;
    host->window = NULL;
    laxi_android_next_gen(&host->window_gen);
    laxi_android_retire_renderer(host);
    ANativeWindow_acquire(window);
    host->window = window;
    host->configured = false;
    host->wants_frame = false;
    host->retry = false;
    host->blur_pending = false;
    if (!host->trapped) {
        // Defer through unpin so any retired renderer for the previous window finishes
        // destroying before the new renderer is created.
        host->configure_pending = true;
        host->configure_force_resize = true;
    }
    if (old_win != NULL) {
        laxi_android_reset_surface_keyboard(host);
        ANativeWindow_release(old_win);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_native_window_resized(ANativeActivity *activity, ANativeWindow *window) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed || host->window != window) return;
    laxi_android_pin(host);
    laxi_android_configure_window_pinned(host, false);
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_native_window_redraw_needed(ANativeActivity *activity, ANativeWindow *window) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed || host->window != window) return;
    laxi_android_pin(host);
    laxi_android_configure_window_pinned(host, true);
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_native_window_destroyed(ANativeActivity *activity, ANativeWindow *window) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->window != window || window == NULL) return;
    laxi_android_pin(host);
    ANativeWindow *old_win = host->window;
    laxi_android_next_gen(&host->window_gen);
    host->window = NULL;
    host->configured = false;
    host->blur_pending = false;
    host->configure_pending = false;
    host->configure_force_resize = false;
    host->wants_frame = false;
    host->retry = false;
    laxi_android_reset_surface_keyboard(host);
    laxi_android_reset_pointer(host);
    laxi_android_retire_renderer(host);
    if (old_win != NULL) {
        ANativeWindow_release(old_win);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_input_queue_created(ANativeActivity *activity, AInputQueue *queue) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed || queue == NULL) return;
    if (host->input_queue == queue) return;
    laxi_android_pin(host);
    if (host->input_queue != NULL && host->input_queue != queue) {
        AInputQueue *old_queue = host->input_queue;
        host->input_queue = NULL;
        host->back_captured = false;
        laxi_android_next_gen(&host->input_queue_gen);
        laxi_android_finish_pending_input(host, old_queue);
        AInputQueue_detachLooper(old_queue);
        if (host->destroyed || host->input_queue != NULL) {
            (void)laxi_android_unpin(host);
            return;
        }
    }
    host->back_captured = false;
    laxi_android_next_gen(&host->input_queue_gen);
    host->input_queue = queue;
    if (host->looper == NULL) {
        host->looper = ALooper_forThread();
    }
    if (host->looper != NULL) {
        ALooper *looper = host->looper;
        uint64_t token = host->frame_token;
        AInputQueue_attachLooper(
            queue,
            looper,
            ALOOPER_POLL_CALLBACK,
            laxi_android_on_input,
            (void *)(uintptr_t)token);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_input_queue_destroyed(ANativeActivity *activity, AInputQueue *queue) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host != NULL) {
        laxi_android_pin(host);
        if (queue != NULL && host->input_queue == queue) {
            host->input_queue = NULL;
            host->back_captured = false;
            laxi_android_next_gen(&host->input_queue_gen);
            laxi_android_finish_pending_input(host, queue);
        }
    }
    if (queue != NULL) {
        AInputQueue_detachLooper(queue);
    }
    if (host != NULL) {
        (void)laxi_android_unpin(host);
    }
}

static void laxi_android_on_content_rect_changed(ANativeActivity *activity, const ARect *rect) {
    (void)activity;
    (void)rect;
}

static void laxi_android_on_configuration_changed(ANativeActivity *activity) {
    LaxiAndroidHost *host = laxi_android_host(activity);
    if (host == NULL || host->destroyed) return;
    laxi_android_pin(host);
    if (host->config != NULL && activity->assetManager != NULL) {
        AConfiguration_fromAssetManager(host->config, activity->assetManager);
    }
    if (!host->destroyed) {
        laxi_android_configure_window_pinned(host, false);
    }
    (void)laxi_android_unpin(host);
}

static void laxi_android_on_low_memory(ANativeActivity *activity) {
    (void)activity;
}

LAXI_ANDROID_EXPORT void ANativeActivity_onCreate(
    ANativeActivity *activity, void *saved_state, size_t saved_state_size) {
    if (activity == NULL || activity->callbacks == NULL) return;

    LaxiAndroidHost *host = (LaxiAndroidHost *)calloc(1, sizeof(*host));
    if (host == NULL) {
        __android_log_print(ANDROID_LOG_ERROR, LAXI_ANDROID_LOG_TAG, "Out of memory allocating host");
        return;
    }

    host->frame_token = laxi_android_slot_alloc(host);
    if (host->frame_token == 0uLL) {
        __android_log_print(ANDROID_LOG_ERROR, LAXI_ANDROID_LOG_TAG, "Active host table full");
        free(host);
        return;
    }

    if (saved_state != NULL && saved_state_size > 0) {
        if (saved_state_size <= LAXI_ANDROID_MAX_SNAPSHOT_BYTES) {
            host->saved_state = (uint8_t *)malloc(saved_state_size);
            if (host->saved_state != NULL) {
                memcpy(host->saved_state, saved_state, saved_state_size);
                host->saved_state_len = saved_state_size;
            } else {
                __android_log_print(
                    ANDROID_LOG_ERROR,
                    LAXI_ANDROID_LOG_TAG,
                    "Out of memory copying initial saved state (%zu bytes)",
                    saved_state_size);
            }
        } else {
            __android_log_print(
                ANDROID_LOG_ERROR,
                LAXI_ANDROID_LOG_TAG,
                "Ignoring oversized saved state (%zu > %u bytes)",
                saved_state_size,
                LAXI_ANDROID_MAX_SNAPSHOT_BYTES);
        }
    }

    host->config = AConfiguration_new();
    if (host->config != NULL && activity->assetManager != NULL) {
        AConfiguration_fromAssetManager(host->config, activity->assetManager);
    }

    host->activity = activity;
    host->ui_thread = pthread_self();
    host->looper = ALooper_forThread();
    host->choreographer = AChoreographer_getInstance();
    host->window_gen = 1uLL;
    host->input_queue_gen = 1uLL;
    host->stopped = true;
    host->paused = true;
    host->active_pointer_id = -1;
    host->scale = laxi_android_read_scale(host->config);

    activity->instance = host;
    activity->callbacks->onStart = laxi_android_on_start;
    activity->callbacks->onResume = laxi_android_on_resume;
    activity->callbacks->onSaveInstanceState = laxi_android_on_save_instance_state;
    activity->callbacks->onPause = laxi_android_on_pause;
    activity->callbacks->onStop = laxi_android_on_stop;
    activity->callbacks->onDestroy = laxi_android_on_destroy;
    activity->callbacks->onWindowFocusChanged = laxi_android_on_window_focus_changed;
    activity->callbacks->onNativeWindowCreated = laxi_android_on_native_window_created;
    activity->callbacks->onNativeWindowResized = laxi_android_on_native_window_resized;
    activity->callbacks->onNativeWindowRedrawNeeded = laxi_android_on_native_window_redraw_needed;
    activity->callbacks->onNativeWindowDestroyed = laxi_android_on_native_window_destroyed;
    activity->callbacks->onInputQueueCreated = laxi_android_on_input_queue_created;
    activity->callbacks->onInputQueueDestroyed = laxi_android_on_input_queue_destroyed;
    activity->callbacks->onContentRectChanged = laxi_android_on_content_rect_changed;
    activity->callbacks->onConfigurationChanged = laxi_android_on_configuration_changed;
    activity->callbacks->onLowMemory = laxi_android_on_low_memory;

    LaxiAndroidRendererOps ops;
    if (laxi_android_copy_renderer_ops(&ops) &&
        ops.on_activity_create != NULL &&
        activity->vm != NULL) {
        ops.on_activity_create(activity->vm);
    }
}

#ifdef LAXI_ANDROID_VIEW
#include "view_jni.inc"
#endif
