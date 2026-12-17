#ifndef WHOPRRR_RENDER_STATE_H
#define WHOPRRR_RENDER_STATE_H

#include <stdbool.h>

// One render consumer. Payloads and their release callbacks belong to the control side.
typedef struct WhoprrrRenderMailbox WhoprrrRenderMailbox;
typedef struct WhoprrrRenderUpdate WhoprrrRenderUpdate;
WhoprrrRenderMailbox *whoprrr_render_mailbox_create(void (*release)(void *));
void whoprrr_render_mailbox_destroy(WhoprrrRenderMailbox *mailbox);
void whoprrr_render_publish(WhoprrrRenderMailbox *mailbox, void *value);
WhoprrrRenderUpdate *whoprrr_render_take(WhoprrrRenderMailbox *mailbox);
void *whoprrr_render_value(WhoprrrRenderUpdate *update);
void whoprrr_render_retire(WhoprrrRenderMailbox *mailbox, WhoprrrRenderUpdate *update);

// A prebuilt engine may have only one render in flight. The control owner keeps the
// published pointer alive until replace returns. Only the control side can wait.
typedef struct WhoprrrRenderSession WhoprrrRenderSession;
WhoprrrRenderSession *whoprrr_render_session_create(void);
void whoprrr_render_session_destroy(WhoprrrRenderSession *session);
bool whoprrr_render_session_available(const WhoprrrRenderSession *session);
void whoprrr_render_session_replace(WhoprrrRenderSession *session, void *value);
void *whoprrr_render_session_begin(WhoprrrRenderSession *session);
void whoprrr_render_session_end(WhoprrrRenderSession *session);

#endif
