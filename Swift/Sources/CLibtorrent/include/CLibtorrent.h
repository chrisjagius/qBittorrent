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
    QBTEventProgress,
    QBTEventMetadata,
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

// Single serial owner. All input objects are borrowed only during a call.
// Nonzero transfer IDs belong to the caller and must never be reused.
typedef struct QBTManager *QBTManagerRef;
QBTManagerRef _Nullable qbt_manager_create(bool offline);
void qbt_manager_destroy(QBTManagerRef _Nonnull manager);
QBTAddResult qbt_manager_add(QBTManagerRef _Nonnull manager, uint64_t id, CFDataRef _Nonnull input,
    bool magnet, CFStringRef _Nonnull directory, bool stopped, CFDataRef _Nullable resume);

// Returned data is retained. The source is bencoded metadata if present,
// otherwise a UTF-8 magnet containing only the verified topic hashes.
CFDataRef _Nullable qbt_manager_copy_resume(QBTManagerRef _Nonnull manager, uint64_t id) CF_RETURNS_RETAINED;
CFDataRef _Nullable qbt_copy_resume_source(CFDataRef _Nonnull resume) CF_RETURNS_RETAINED;
typedef struct {
    bool stopped;
    int32_t downloadLimit;
    int32_t uploadLimit;
    // Reported presence flags only. No payload has been verified.
    int32_t recordedPieces;
} QBTResumePolicy;
// Writes policy on success and returns one priority byte per native index.
CFDataRef _Nullable qbt_copy_resume_priorities(CFDataRef _Nonnull resume,
    QBTResumePolicy * _Nonnull policy) CF_RETURNS_RETAINED;

// One borrowed priority byte per visible file, in native order.
bool qbt_accept_metadata(QBTManagerRef _Nonnull manager, uint64_t id, CFDataRef _Nonnull priorities);

typedef CF_ENUM(int32_t, QBTCommand) {
    QBTCommandStart,
    QBTCommandStop,
    QBTCommandRecheck,
    QBTCommandRemove,
    QBTCommandUp,
    QBTCommandDown,
    QBTCommandTop,
    QBTCommandBottom
};
bool qbt_command(QBTManagerRef _Nonnull manager, uint64_t id, QBTCommand command);
bool qbt_peer(QBTManagerRef _Nonnull manager, uint64_t id, uint16_t port);
bool qbt_priority(QBTManagerRef _Nonnull manager, uint64_t id, int32_t index, uint8_t priority);
bool qbt_limits(QBTManagerRef _Nonnull manager, uint64_t id, int32_t download, int32_t upload);
bool qbt_trackers(QBTManagerRef _Nonnull manager, uint64_t id, CFArrayRef _Nonnull urls);

// Padding entries have size -1. Returned strings are owned by the caller.
CFDataRef _Nullable qbt_copy_hashes(QBTManagerRef _Nonnull manager, uint64_t id) CF_RETURNS_RETAINED;
int32_t qbt_file_count(QBTManagerRef _Nonnull manager, uint64_t id);
int64_t qbt_file_size(QBTManagerRef _Nonnull manager, uint64_t id, int32_t index);
CFStringRef _Nullable qbt_copy_path(QBTManagerRef _Nonnull manager, uint64_t id, int32_t index) CF_RETURNS_RETAINED;

typedef struct {
    QBTEvent kind;
    uint64_t id;
    int64_t bytes;
} QBTNotification;

// Wait once, then drain the copied batch without waiting until idle.
QBTNotification qbt_next(QBTManagerRef _Nonnull manager, bool wait);

#ifdef __cplusplus
}
#endif
