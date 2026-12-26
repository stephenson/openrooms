#include "RoomRTC.h"

#define GST_USE_UNSTABLE_API
#include <gst/app/gstappsink.h>
#include <gst/app/gstappsrc.h>
#include <gst/gst.h>
#include <gst/sdp/sdp.h>
#include <gst/video/video.h>
#include <gst/webrtc/webrtc.h>
#include <stdio.h>
#include <string.h>

#define VIDEO_RTP_CAPS                                                                                         \
    "application/x-rtp,media=video,encoding-name=H264,payload=102,clock-rate=90000,packetization-mode=(string)1," \
    "profile-level-id=(string)420033"

struct RoomRTC {
    GstElement *pipeline;
    GstElement *webrtc;
    GstElement *video_src;
    GstElement *audio_src;
    GstVideoInfo video_info;
    gint video_level;
    gint64 next_frame;
    RoomRTCCallbacks callbacks;
    gint stopped;
    gint local_description_set;
    gint offer_delivered;
};

static const char *required_elements[] = {
    "webrtcbin", "nicesrc", "dtlssrtpenc", "appsrc", "appsink", "vtenc_h264", "h264parse", "rtph264pay",
    "rtph264depay", "vtdec", "rtpopusdepay", "rtpbin", "srtpdec", "dtlssrtpdec", "nicesink",
    "opusenc", "opusdec", "rtpopuspay", "decodebin", "videoconvert", "videoscale", "audioconvert", "audioresample", NULL,
};

static void configure_recovery(GstBin *pipeline, GstBin *parent, GstElement *element, gpointer data) {
    GstElementFactory *factory = gst_element_get_factory(element);
    if (!factory) return;
    const gchar *name = gst_plugin_feature_get_name(factory);
    if (g_str_equal(name, "rtpjitterbuffer")) {
        g_object_set(element, "do-lost", TRUE, NULL);
    } else if (g_str_equal(name, "opusdec")) {
        g_object_set(element, "plc", TRUE, "use-inband-fec", TRUE, NULL);
    }
}

static void set_error(char *error, size_t error_size, const char *message) {
    if (error && error_size > 0) {
        snprintf(error, error_size, "%s", message);
    }
}

static bool is_stopped(RoomRTC *rtc) {
    return g_atomic_int_get(&rtc->stopped) != 0;
}

static void report_error(RoomRTC *rtc, const char *message) {
    if (!is_stopped(rtc) && rtc->callbacks.on_error) {
        rtc->callbacks.on_error(rtc->callbacks.context, message);
    }
}

bool room_rtc_initialize(char *error, size_t error_size) {
    GError *init_error = NULL;
    if (!gst_init_check(NULL, NULL, &init_error)) {
        set_error(error, error_size, init_error ? init_error->message : "GStreamer failed to initialize");
        g_clear_error(&init_error);
        return false;
    }
    for (const char **name = required_elements; *name; name++) {
        GstElementFactory *factory = gst_element_factory_find(*name);
        if (!factory) {
            char message[128];
            snprintf(message, sizeof message, "GStreamer element %s is missing", *name);
            set_error(error, error_size, message);
            return false;
        }
        gst_object_unref(factory);
    }
    return true;
}

static GstBusSyncReply on_bus_message(GstBus *bus, GstMessage *message, gpointer user_data) {
    RoomRTC *rtc = user_data;
    if (GST_MESSAGE_TYPE(message) == GST_MESSAGE_ERROR) {
        GError *bus_error = NULL;
        gst_message_parse_error(message, &bus_error, NULL);
        report_error(rtc, bus_error ? bus_error->message : "Media pipeline error");
        g_clear_error(&bus_error);
    }
    return GST_BUS_DROP;
}

static void deliver_offer_if_ready(RoomRTC *rtc) {
    if (is_stopped(rtc) || !g_atomic_int_get(&rtc->local_description_set)) {
        return;
    }
    GstWebRTCICEGatheringState gathering;
    g_object_get(rtc->webrtc, "ice-gathering-state", &gathering, NULL);
    if (gathering != GST_WEBRTC_ICE_GATHERING_STATE_COMPLETE) {
        return;
    }
    GstWebRTCSessionDescription *local = NULL;
    g_object_get(rtc->webrtc, "local-description", &local, NULL);
    if (!local) {
        return;
    }
    if (g_atomic_int_compare_and_exchange(&rtc->offer_delivered, 0, 1)) {
        gchar *text = gst_sdp_message_as_text(local->sdp);
        if (rtc->callbacks.on_offer) {
            rtc->callbacks.on_offer(rtc->callbacks.context, text);
        }
        g_free(text);
    }
    gst_webrtc_session_description_free(local);
}

static void on_local_description_set(GstPromise *promise, gpointer user_data) {
    RoomRTC *rtc = user_data;
    gst_promise_unref(promise);
    g_atomic_int_set(&rtc->local_description_set, 1);
    deliver_offer_if_ready(rtc);
}

static void on_offer_created(GstPromise *promise, gpointer user_data) {
    RoomRTC *rtc = user_data;
    GstWebRTCSessionDescription *offer = NULL;
    if (gst_promise_wait(promise) == GST_PROMISE_RESULT_REPLIED) {
        const GstStructure *reply = gst_promise_get_reply(promise);
        if (reply) {
            gst_structure_get(reply, "offer", GST_TYPE_WEBRTC_SESSION_DESCRIPTION, &offer, NULL);
        }
    }
    gst_promise_unref(promise);
    if (!offer) {
        report_error(rtc, "Could not create the WebRTC offer");
        return;
    }
    GstPromise *set_promise = gst_promise_new_with_change_func(on_local_description_set, rtc, NULL);
    g_signal_emit_by_name(rtc->webrtc, "set-local-description", offer, set_promise);
    gst_webrtc_session_description_free(offer);
}

static void on_gathering_state(GObject *object, GParamSpec *pspec, gpointer user_data) {
    deliver_offer_if_ready(user_data);
}

static void on_connection_state(GObject *object, GParamSpec *pspec, gpointer user_data) {
    RoomRTC *rtc = user_data;
    GstWebRTCPeerConnectionState state;
    g_object_get(object, "connection-state", &state, NULL);
    if (!is_stopped(rtc) && rtc->callbacks.on_state) {
        rtc->callbacks.on_state(rtc->callbacks.context, (RoomRTCState)state);
    }
}

static GstFlowReturn on_video_sample(GstAppSink *sink, gpointer user_data) {
    RoomRTC *rtc = user_data;
    GstSample *sample = gst_app_sink_pull_sample(sink);
    if (!sample) {
        return GST_FLOW_EOS;
    }
    GstVideoInfo info;
    GstVideoFrame frame;
    if (!is_stopped(rtc) && rtc->callbacks.on_video && gst_video_info_from_caps(&info, gst_sample_get_caps(sample)) &&
        gst_video_frame_map(&frame, &info, gst_sample_get_buffer(sample), GST_MAP_READ)) {
        rtc->callbacks.on_video(rtc->callbacks.context, GST_VIDEO_FRAME_PLANE_DATA(&frame, 0),
                                GST_VIDEO_FRAME_PLANE_STRIDE(&frame, 0), GST_VIDEO_FRAME_WIDTH(&frame),
                                GST_VIDEO_FRAME_HEIGHT(&frame));
        gst_video_frame_unmap(&frame);
    }
    gst_sample_unref(sample);
    return GST_FLOW_OK;
}

static GstFlowReturn on_audio_sample(GstAppSink *sink, gpointer user_data) {
    RoomRTC *rtc = user_data;
    GstSample *sample = gst_app_sink_pull_sample(sink);
    if (!sample) {
        return GST_FLOW_EOS;
    }
    GstMapInfo map;
    GstBuffer *buffer = gst_sample_get_buffer(sample);
    if (!is_stopped(rtc) && rtc->callbacks.on_audio && gst_buffer_map(buffer, &map, GST_MAP_READ)) {
        rtc->callbacks.on_audio(rtc->callbacks.context, (const float *)map.data, map.size / sizeof(float));
        gst_buffer_unmap(buffer, &map);
    }
    gst_sample_unref(sample);
    return GST_FLOW_OK;
}

static void on_decoded_pad(GstElement *decodebin, GstPad *pad, gpointer user_data) {
    RoomRTC *rtc = user_data;
    GstCaps *caps = gst_pad_get_current_caps(pad);
    if (!caps) {
        caps = gst_pad_query_caps(pad, NULL);
    }
    const gchar *media = gst_structure_get_name(gst_caps_get_structure(caps, 0));
    bool is_video = g_str_has_prefix(media, "video/");
    bool is_audio = g_str_has_prefix(media, "audio/");
    gst_caps_unref(caps);

    const char *description;
    GCallback on_sample;
    if (is_video) {
        description = "queue leaky=downstream max-size-buffers=2 max-size-bytes=0 max-size-time=0 ! videoconvert ! "
                      "videoscale add-borders=true ! "
                      "video/x-raw,format=BGRA,width=1920,height=1080,pixel-aspect-ratio=1/1 ! "
                      "appsink name=sink emit-signals=true sync=false max-buffers=2 drop=true";
        on_sample = G_CALLBACK(on_video_sample);
    } else if (is_audio) {
        description = "queue leaky=downstream max-size-time=200000000 ! audioconvert ! audioresample ! "
                      "audio/x-raw,format=F32LE,rate=48000,channels=1,layout=interleaved ! "
                      "appsink name=sink emit-signals=true sync=false";
        on_sample = G_CALLBACK(on_audio_sample);
    } else {
        return;
    }

    GError *parse_error = NULL;
    GstElement *bin = gst_parse_bin_from_description(description, TRUE, &parse_error);
    if (!bin) {
        report_error(rtc, parse_error ? parse_error->message : "Could not build the receive pipeline");
        g_clear_error(&parse_error);
        return;
    }
    GstElement *sink = gst_bin_get_by_name(GST_BIN(bin), "sink");
    g_signal_connect(sink, "new-sample", on_sample, rtc);
    gst_object_unref(sink);
    gst_bin_add(GST_BIN(rtc->pipeline), bin);
    gst_element_sync_state_with_parent(bin);
    GstPad *bin_sink = gst_element_get_static_pad(bin, "sink");
    if (gst_pad_link(pad, bin_sink) != GST_PAD_LINK_OK) {
        report_error(rtc, "Could not link the received stream");
    }
    gst_object_unref(bin_sink);
}

static void on_incoming_stream(GstElement *webrtc, GstPad *pad, gpointer user_data) {
    RoomRTC *rtc = user_data;
    if (GST_PAD_DIRECTION(pad) != GST_PAD_SRC) {
        return;
    }
    GstElement *decodebin = gst_element_factory_make("decodebin", NULL);
    g_signal_connect(decodebin, "pad-added", G_CALLBACK(on_decoded_pad), rtc);
    gst_bin_add(GST_BIN(rtc->pipeline), decodebin);
    gst_element_sync_state_with_parent(decodebin);
    GstPad *sink = gst_element_get_static_pad(decodebin, "sink");
    gst_pad_link(pad, sink);
    gst_object_unref(sink);
}

static GstElement *add_send_branch(RoomRTC *rtc, const char *description, GstWebRTCRTPTransceiverDirection direction,
                                   char *error, size_t error_size) {
    GError *parse_error = NULL;
    GstElement *bin = gst_parse_bin_from_description(description, TRUE, &parse_error);
    if (!bin) {
        set_error(error, error_size, parse_error ? parse_error->message : "Could not build the send pipeline");
        g_clear_error(&parse_error);
        return NULL;
    }
    gst_bin_add(GST_BIN(rtc->pipeline), bin);
    GstPad *source = gst_element_get_static_pad(bin, "src");
    GstPad *sink = gst_element_request_pad_simple(rtc->webrtc, "sink_%u");
    GstPadLinkReturn linked = gst_pad_link(source, sink);
    GstWebRTCRTPTransceiver *transceiver = NULL;
    g_object_get(sink, "transceiver", &transceiver, NULL);
    if (transceiver) {
        g_object_set(transceiver, "direction", direction, NULL);
        gst_object_unref(transceiver);
    }
    gst_object_unref(source);
    gst_object_unref(sink);
    if (linked != GST_PAD_LINK_OK) {
        set_error(error, error_size, "Could not link the send pipeline to WebRTC");
        return NULL;
    }
    return gst_bin_get_by_name(GST_BIN(bin), "source");
}

RoomRTC *room_rtc_new(RoomRTCMode mode, int width, int height, bool hevc, RoomRTCCallbacks callbacks, char *error,
                      size_t error_size) {
    bool shares_screen = mode != RoomRTCModeDevices;
    bool uses_room_devices = mode != RoomRTCModeScreen;
    RoomRTC *rtc = g_new0(RoomRTC, 1);
    rtc->callbacks = callbacks;

    rtc->pipeline = gst_pipeline_new("room");
    g_signal_connect(rtc->pipeline, "deep-element-added", G_CALLBACK(configure_recovery), NULL);
    rtc->webrtc = gst_element_factory_make("webrtcbin", "webrtc");
    g_object_set(rtc->webrtc, "bundle-policy", GST_WEBRTC_BUNDLE_POLICY_MAX_BUNDLE, "latency", 80u, NULL);
    gst_bin_add(GST_BIN(rtc->pipeline), rtc->webrtc);

    GstBus *bus = gst_element_get_bus(rtc->pipeline);
    gst_bus_set_sync_handler(bus, on_bus_message, rtc, NULL);
    gst_object_unref(bus);

    if (shares_screen) {
        bool high_resolution = width > 1920 || height > 1080;
        GstRegistry *registry = gst_registry_get();
        hevc = hevc && high_resolution && gst_registry_check_feature_version(registry, "vtenc_h265", 1, 0, 0) &&
               gst_registry_check_feature_version(registry, "h265parse", 1, 0, 0) &&
               gst_registry_check_feature_version(registry, "rtph265pay", 1, 0, 0);
        const char *payload = hevc
            ? "video/x-h265,profile=main ! h265parse ! rtph265pay config-interval=-1 aggregate-mode=zero-latency pt=104 ! "
              "capsfilter caps=\"application/x-rtp,media=video,encoding-name=H265,payload=104,clock-rate=90000\""
            : "video/x-h264,profile=baseline ! h264parse ! rtph264pay config-interval=-1 aggregate-mode=zero-latency pt=102 ! "
              "capsfilter caps=\"" VIDEO_RTP_CAPS "\"";
        gst_video_info_set_format(&rtc->video_info, GST_VIDEO_FORMAT_NV12, width, height);
        gchar *video = g_strdup_printf(
            "appsrc name=source is-live=true format=time do-timestamp=true max-buffers=2 leaky-type=downstream "
            "caps=video/x-raw,format=NV12,width=%d,height=%d,framerate=30/1,colorimetry=bt709 ! "
            "queue leaky=downstream max-size-buffers=2 max-size-bytes=0 max-size-time=0 ! "
            "videoscale ! capsfilter name=quality caps=video/x-raw,width=%d,height=%d ! "
            "%s name=encoder realtime=true allow-frame-reordering=false max-keyframe-interval=30 bitrate=%d ! %s",
            width, height, width, height,
            hevc ? "vtenc_h265" : "videoconvert n-threads=2 ! video/x-raw,format=UYVY ! vtenc_h264",
            high_resolution ? 18000 : 6000, payload);
        rtc->video_src = add_send_branch(rtc, video,
                                         uses_room_devices && !hevc ? GST_WEBRTC_RTP_TRANSCEIVER_DIRECTION_SENDRECV
                                                           : GST_WEBRTC_RTP_TRANSCEIVER_DIRECTION_SENDONLY,
                                         error, error_size);
        g_free(video);
        if (!rtc->video_src) {
            room_rtc_free(rtc);
            return NULL;
        }
    }
    if (uses_room_devices && (!shares_screen || hevc)) {
        GstCaps *caps = gst_caps_from_string(VIDEO_RTP_CAPS);
        GstWebRTCRTPTransceiver *transceiver = NULL;
        g_signal_emit_by_name(rtc->webrtc, "add-transceiver", GST_WEBRTC_RTP_TRANSCEIVER_DIRECTION_RECVONLY, caps,
                              &transceiver);
        gst_caps_unref(caps);
        g_clear_object(&transceiver);
    }

    if (uses_room_devices) {
        rtc->audio_src = add_send_branch(
            rtc,
            "appsrc name=source is-live=true format=time do-timestamp=true "
            "caps=audio/x-raw,format=F32LE,rate=48000,channels=1,layout=interleaved ! "
            "queue leaky=downstream max-size-time=200000000 ! audioconvert ! audioresample ! "
            "opusenc bitrate=32000 frame-size=20 audio-type=voice inband-fec=true packet-loss-percentage=10 ! rtpopuspay pt=111 ! "
            "capsfilter caps=\"application/x-rtp,media=audio,encoding-name=OPUS,payload=111,clock-rate=48000,"
            "encoding-params=(string)2\"",
            GST_WEBRTC_RTP_TRANSCEIVER_DIRECTION_SENDRECV, error, error_size);
        if (!rtc->audio_src) {
            room_rtc_free(rtc);
            return NULL;
        }
        g_signal_connect(rtc->webrtc, "pad-added", G_CALLBACK(on_incoming_stream), rtc);
    }

    g_signal_connect(rtc->webrtc, "notify::ice-gathering-state", G_CALLBACK(on_gathering_state), rtc);
    g_signal_connect(rtc->webrtc, "notify::connection-state", G_CALLBACK(on_connection_state), rtc);

    if (gst_element_set_state(rtc->pipeline, GST_STATE_PLAYING) == GST_STATE_CHANGE_FAILURE) {
        set_error(error, error_size, "Could not start the media pipeline");
        room_rtc_free(rtc);
        return NULL;
    }
    return rtc;
}

void room_rtc_create_offer(RoomRTC *rtc) {
    GstPromise *promise = gst_promise_new_with_change_func(on_offer_created, rtc, NULL);
    g_signal_emit_by_name(rtc->webrtc, "create-offer", NULL, promise);
}

bool room_rtc_set_answer(RoomRTC *rtc, const char *sdp, char *error, size_t error_size) {
    GstSDPMessage *message = NULL;
    gst_sdp_message_new(&message);
    if (gst_sdp_message_parse_buffer((const guint8 *)sdp, (guint)strlen(sdp), message) != GST_SDP_OK) {
        gst_sdp_message_free(message);
        set_error(error, error_size, "The room sent an invalid answer");
        return false;
    }
    GstWebRTCSessionDescription *answer = gst_webrtc_session_description_new(GST_WEBRTC_SDP_TYPE_ANSWER, message);
    GstPromise *promise = gst_promise_new();
    g_signal_emit_by_name(rtc->webrtc, "set-remote-description", answer, promise);
    GstPromiseResult result = gst_promise_wait(promise);
    const GstStructure *reply = gst_promise_get_reply(promise);
    GError *answer_error = NULL;
    if (reply && gst_structure_has_field(reply, "error")) {
        gst_structure_get(reply, "error", G_TYPE_ERROR, &answer_error, NULL);
    }
    gst_promise_unref(promise);
    gst_webrtc_session_description_free(answer);
    if (result != GST_PROMISE_RESULT_REPLIED || answer_error) {
        set_error(error, error_size, answer_error ? answer_error->message : "The room answer was rejected");
        g_clear_error(&answer_error);
        return false;
    }
    return true;
}

void room_rtc_video_level(RoomRTC *rtc, int level) {
    if (!rtc->video_src || level < 0 || level > 3 || rtc->video_level == level) return;
    rtc->video_level = level;
    rtc->next_frame = 0;
    int width = rtc->video_info.width, height = rtc->video_info.height;
    const guint rates[] = {width > 1920 || height > 1080 ? 18000u : 6000u, 4000, 1800, 600};
    const int heights[] = {2160, 1080, 720, 540};
    double scale = MIN(1.0, MIN(heights[level] / (double)height, heights[level] * 16.0 / (9 * width)));
    GstCaps *caps = gst_caps_new_simple("video/x-raw", "width", G_TYPE_INT, MAX(2, (int)(width * scale) & ~1),
                                        "height", G_TYPE_INT, MAX(2, (int)(height * scale) & ~1), NULL);
    GstElement *filter = gst_bin_get_by_name(GST_BIN(rtc->pipeline), "quality");
    GstElement *encoder = gst_bin_get_by_name(GST_BIN(rtc->pipeline), "encoder");
    g_object_set(encoder, "bitrate", rates[level], NULL);
    g_object_set(filter, "caps", caps, NULL);
    gst_caps_unref(caps);
    gst_object_unref(filter);
    gst_object_unref(encoder);
}

void room_rtc_push_nv12(RoomRTC *rtc, const uint8_t *y, size_t y_stride, const uint8_t *uv, size_t uv_stride) {
    if (!rtc->video_src) {
        return;
    }
    if (rtc->video_level > 0) {
        const int fps[] = {30, 15, 10, 5};
        gint64 now = g_get_monotonic_time();
        if (now < rtc->next_frame) return;
        rtc->next_frame = now + G_USEC_PER_SEC / fps[rtc->video_level] - 3000;
    }
    GstBuffer *buffer = gst_buffer_new_allocate(NULL, GST_VIDEO_INFO_SIZE(&rtc->video_info), NULL);
    GstVideoFrame frame;
    if (!gst_video_frame_map(&frame, &rtc->video_info, buffer, GST_MAP_WRITE)) {
        gst_buffer_unref(buffer);
        return;
    }
    const uint8_t *planes[2] = {y, uv};
    size_t strides[2] = {y_stride, uv_stride};
    for (guint plane = 0; plane < 2; plane++) {
        uint8_t *destination = GST_VIDEO_FRAME_PLANE_DATA(&frame, plane);
        gint destination_stride = GST_VIDEO_FRAME_PLANE_STRIDE(&frame, plane);
        gint row_bytes = GST_VIDEO_FRAME_COMP_WIDTH(&frame, plane) * GST_VIDEO_FRAME_COMP_PSTRIDE(&frame, plane);
        gint rows = GST_VIDEO_FRAME_COMP_HEIGHT(&frame, plane);
        for (gint row = 0; row < rows; row++) {
            memcpy(destination + row * destination_stride, planes[plane] + row * strides[plane], row_bytes);
        }
    }
    gst_video_frame_unmap(&frame);
    gst_app_src_push_buffer(GST_APP_SRC(rtc->video_src), buffer);
}

void room_rtc_push_audio(RoomRTC *rtc, const float *samples, size_t count) {
    if (!rtc->audio_src || count == 0) {
        return;
    }
    GstBuffer *buffer = gst_buffer_new_memdup(samples, count * sizeof(float));
    gst_app_src_push_buffer(GST_APP_SRC(rtc->audio_src), buffer);
}

void room_rtc_free(RoomRTC *rtc) {
    if (!rtc) {
        return;
    }
    g_atomic_int_set(&rtc->stopped, 1);
    g_signal_handlers_disconnect_by_data(rtc->webrtc, rtc);
    gst_element_set_state(rtc->pipeline, GST_STATE_NULL);
    GstBus *bus = gst_element_get_bus(rtc->pipeline);
    gst_bus_set_sync_handler(bus, NULL, NULL, NULL);
    gst_object_unref(bus);
    g_clear_object(&rtc->video_src);
    g_clear_object(&rtc->audio_src);
    gst_object_unref(rtc->pipeline);
    g_free(rtc);
}
