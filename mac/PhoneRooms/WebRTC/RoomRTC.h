#ifndef ROOM_RTC_H
#define ROOM_RTC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct RoomRTC RoomRTC;

typedef enum {
    RoomRTCStateNew = 0,
    RoomRTCStateConnecting = 1,
    RoomRTCStateConnected = 2,
    RoomRTCStateDisconnected = 3,
    RoomRTCStateFailed = 4,
    RoomRTCStateClosed = 5,
} RoomRTCState;

typedef enum {
    RoomRTCModeScreen = 0,
    RoomRTCModeConference = 1,
    RoomRTCModeDevices = 2,
} RoomRTCMode;

typedef struct {
    void *context;
    void (*on_offer)(void *context, const char *sdp);
    void (*on_state)(void *context, RoomRTCState state);
    void (*on_error)(void *context, const char *message);
    void (*on_video)(void *context, const uint8_t *bgra, size_t stride, int width, int height);
    void (*on_audio)(void *context, const float *samples, size_t count);
} RoomRTCCallbacks;

bool room_rtc_initialize(char *error, size_t error_size);
RoomRTC *room_rtc_new(RoomRTCMode mode, int width, int height, bool hevc, RoomRTCCallbacks callbacks, char *error, size_t error_size);
void room_rtc_create_offer(RoomRTC *rtc);
bool room_rtc_set_answer(RoomRTC *rtc, const char *sdp, char *error, size_t error_size);
void room_rtc_video_level(RoomRTC *rtc, int level);
void room_rtc_push_nv12(RoomRTC *rtc, const uint8_t *y, size_t y_stride, const uint8_t *uv, size_t uv_stride);
void room_rtc_push_audio(RoomRTC *rtc, const float *samples, size_t count);
void room_rtc_free(RoomRTC *rtc);

#endif
