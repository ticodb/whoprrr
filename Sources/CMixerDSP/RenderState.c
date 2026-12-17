#include "RenderState.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2,
               "Render state publication must be lock-free");

struct WhoprrrRenderUpdate {
    void *value;
    WhoprrrRenderUpdate *next;
};

struct WhoprrrRenderMailbox {
    _Atomic(WhoprrrRenderUpdate *) pending;
    _Atomic(WhoprrrRenderUpdate *) retired;
    void (*release)(void *);
};

static void release_updates(const WhoprrrRenderMailbox *mailbox, WhoprrrRenderUpdate *update) {
    while (update) {
        WhoprrrRenderUpdate *next = update->next;
        mailbox->release(update->value);
        free(update);
        update = next;
    }
}

WhoprrrRenderMailbox *whoprrr_render_mailbox_create(void (*release)(void *)) {
    WhoprrrRenderMailbox *mailbox = calloc(1, sizeof(*mailbox));
    if (!mailbox) return NULL;
    atomic_init(&mailbox->pending, NULL);
    atomic_init(&mailbox->retired, NULL);
    mailbox->release = release;
    return mailbox;
}

void whoprrr_render_mailbox_destroy(WhoprrrRenderMailbox *mailbox) {
    release_updates(mailbox, atomic_load_explicit(&mailbox->pending, memory_order_relaxed));
    release_updates(mailbox, atomic_load_explicit(&mailbox->retired, memory_order_relaxed));
    free(mailbox);
}

void whoprrr_render_publish(WhoprrrRenderMailbox *mailbox, void *value) {
    WhoprrrRenderUpdate *update = malloc(sizeof(*update));
    if (!update) { mailbox->release(value); return; }
    *update = (WhoprrrRenderUpdate){ .value = value };
    release_updates(mailbox, atomic_exchange_explicit(&mailbox->retired, NULL, memory_order_acquire));
    release_updates(mailbox, atomic_exchange_explicit(&mailbox->pending, update, memory_order_acq_rel));
}

WhoprrrRenderUpdate *whoprrr_render_take(WhoprrrRenderMailbox *mailbox) {
    if (!atomic_load_explicit(&mailbox->pending, memory_order_relaxed)) return NULL;
    return atomic_exchange_explicit(&mailbox->pending, NULL, memory_order_acquire);
}

void *whoprrr_render_value(WhoprrrRenderUpdate *update) { return update->value; }

void whoprrr_render_retire(WhoprrrRenderMailbox *mailbox, WhoprrrRenderUpdate *update) {
    if (!update) return;
    update->next = atomic_load_explicit(&mailbox->retired, memory_order_relaxed);
    // Only this render consumer pushes. If control cleared the list, retrying with NULL succeeds.
    while (!atomic_compare_exchange_strong_explicit(&mailbox->retired, &update->next, update,
                                                     memory_order_release, memory_order_relaxed)) {}
}

struct WhoprrrRenderSession {
    _Atomic(void *) value;
    atomic_ullong reader;
};

WhoprrrRenderSession *whoprrr_render_session_create(void) {
    WhoprrrRenderSession *session = calloc(1, sizeof(*session));
    if (!session) return NULL;
    atomic_init(&session->value, NULL);
    atomic_init(&session->reader, 0);
    return session;
}

void whoprrr_render_session_destroy(WhoprrrRenderSession *session) { free(session); }

bool whoprrr_render_session_available(const WhoprrrRenderSession *session) {
    return atomic_load_explicit(&session->value, memory_order_relaxed) != NULL;
}

void whoprrr_render_session_replace(WhoprrrRenderSession *session, void *value) {
    // The sequentially consistent pointer and reader operations establish that a reader
    // either loaded the old pointer before this exchange or can only see the new pointer.
    if (!atomic_exchange(&session->value, value)) return;
    unsigned long long reader = atomic_load(&session->reader);
    if (reader & 1) {
        while (atomic_load(&session->reader) == reader) usleep(100);
    }
}

void *whoprrr_render_session_begin(WhoprrrRenderSession *session) {
    if (!whoprrr_render_session_available(session)) return NULL;
    unsigned long long reader = atomic_load(&session->reader);
    if ((reader & 1) || !atomic_compare_exchange_strong(&session->reader, &reader, reader + 1)) return NULL;
    void *value = atomic_load(&session->value);
    if (!value) whoprrr_render_session_end(session);
    return value;
}

void whoprrr_render_session_end(WhoprrrRenderSession *session) {
    atomic_fetch_add(&session->reader, 1);
}
