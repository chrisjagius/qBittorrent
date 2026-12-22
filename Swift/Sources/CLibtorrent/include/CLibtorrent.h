#pragma once

#include <CoreFoundation/CoreFoundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns a retained copy of v1 (20 bytes), v2 (32), or v1 followed by v2 (52).
// Input bytes are borrowed for this call. Invalid input returns NULL.
CFDataRef _Nullable qbt_copy_identity(CFDataRef _Nonnull input, bool magnet) CF_RETURNS_RETAINED;

// One serial owner. No callbacks enter Swift. Destroy only after the final poll.
typedef struct QBTSession *QBTSessionRef;
QBTSessionRef _Nullable qbt_create(void);
void qbt_destroy(QBTSessionRef _Nonnull session);

typedef CF_ENUM(int32_t, QBTEvent) {
    QBTEventIdle,
    QBTEventListening,
    QBTEventChecked,
    QBTEventFinished,
    QBTEventPaused,
    QBTEventFailure
};

// Waits at most 40 ms for alerts, then copies a batch before the next pop.
QBTEvent qbt_poll(QBTSessionRef _Nonnull session);
uint16_t qbt_port(QBTSessionRef _Nonnull session);

// One synthetic file per session. The caller owns the private test directory.
typedef CF_ENUM(int32_t, QBTAddResult) {
    QBTAddResultSuccess,
    QBTAddResultBusy,
    QBTAddResultMetadata,
    QBTAddResultCheckpoint,
    QBTAddResultFailure
};
QBTAddResult qbt_add(QBTSessionRef _Nonnull session, CFDataRef _Nonnull metadata,
    CFDataRef _Nullable resume, CFStringRef _Nonnull directory, bool firstHalf);
bool qbt_connect(QBTSessionRef _Nonnull session, uint16_t port);
bool qbt_pause(QBTSessionRef _Nonnull session);
int32_t qbt_piece_count(QBTSessionRef _Nonnull session);
CFDataRef _Nullable qbt_copy_resume(QBTSessionRef _Nonnull session) CF_RETURNS_RETAINED;

#ifdef __cplusplus
}
#endif
