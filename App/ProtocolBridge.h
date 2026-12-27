#ifndef XIAOMEI_PROTOCOL_BRIDGE_H
#define XIAOMEI_PROTOCOL_BRIDGE_H
#include <stddef.h>
#include <stdint.h>
/// NewSync family for local archive labels; 17 and 2 are both ModContact.
uint8_t xm_sync_command_family(int32_t command);
/// 0 invalid, 1 built-in, 2 group, 3 business lookup candidate, 4 ordinary, 5 unclassified.
uint8_t xm_conversation_peer_family(const uint8_t *id, size_t len);

/// Alphabetic bucket and normalized UTF-8 primary sort key. No account or network access.
size_t xm_contact_search_initials(const uint8_t *input, size_t len, uint8_t *output, size_t capacity);
size_t xm_contact_sort_primary(const uint8_t *input, size_t len, uint8_t *output, size_t capacity);

/// Both functions return a required length, or zero on failure. Null or
/// undersized output buffers do not get written.
size_t xm_fixture_sync_packet(const uint8_t *prior, size_t prior_len,
                              uint8_t *output, size_t capacity);

/// Interpret a sync packet from an authenticated source (or the offline fixture).
/// This function decodes; it does not authenticate the source.
size_t xm_decode_sync_json(const uint8_t *input, size_t input_len,
                           const uint8_t *prior, size_t prior_len,
                           const uint8_t *account, size_t account_len,
                           uint8_t *output, size_t capacity);
/// A bounded, loopback-only transport check. Call off the UI thread.
uint8_t xm_loopback_check(void);
/// Returns the upstream correlation ID for a 36-byte lowercase UUID, or zero.
uint8_t xm_share_thumbnail_valid(const uint8_t *input, size_t count);
uint32_t xm_text_client_id(const uint8_t *task, size_t count);

/// A single owner. Keep it live during call/cancel. These functions do not
/// expose account credentials. Free off the UI thread after all calls return.
typedef struct XMNativeSession XMNativeSession;
typedef struct { const uint8_t *bytes; size_t len; } XMNativeReply;
/// Worker-only DNS preparation for the built-in route; does not log in.
XMNativeReply xm_session_prepare_direct_profile(const uint8_t *account, size_t len);
XMNativeReply xm_session_prepare_direct_discovery(void);
XMNativeReply xm_session_refresh_direct_profile(const uint8_t *input, size_t len);
/// Fresh phone QR owner. No account or vault is installed before acceptance.
XMNativeSession *xm_session_new_for_direct_discovery(const uint8_t *input, size_t len,
    const uint8_t *installation, size_t installation_len);
uint8_t xm_session_is_direct_profile(const uint8_t *input, size_t len);
// Zero means invalid data. Optional bits mean at least one approved host
// is pinned for that purpose, not that it is reachable or authenticated.
#define XM_DIRECT_ROUTE_VALID 0x01
#define XM_DIRECT_ROUTE_AVATAR 0x02
#define XM_DIRECT_ROUTE_STICKER 0x04
#define XM_DIRECT_ROUTE_WECOM 0x08
#define XM_DIRECT_ROUTE_CHANNELS_COVER 0x10
#define XM_DIRECT_ROUTE_SHORT_IPV6 0x20
#define XM_DIRECT_ROUTE_LONG_IPV6 0x40
uint32_t xm_session_direct_route_coverage(const uint8_t *input, size_t len);
// Worker only: TCP handshakes to the two saved direct bootstrap routes; no payload.
XMNativeReply xm_session_probe_direct_routes(const uint8_t *input, size_t len);
uint8_t xm_session_direct_profiles_match(const uint8_t *route, size_t route_len,
                                         const uint8_t *vault, size_t vault_len);
XMNativeSession *xm_session_new_with_direct_route(const uint8_t *route, size_t route_len,
                                                   const uint8_t *vault, size_t vault_len,
                                                   const uint8_t *installation, size_t installation_len);
XMNativeSession *xm_session_new(const uint8_t *input, size_t len);
XMNativeSession *xm_session_new_with_installation(const uint8_t *input, size_t len,
                                                   const uint8_t *installation, size_t installation_len);
XMNativeReply xm_session_call(const XMNativeSession *session, const uint8_t *input, size_t len);
XMNativeReply xm_session_call_forwarded(const XMNativeSession *session, const uint8_t *input, size_t len);
/// Move a loaded package out of a revoked, drained owner. No login or RPC.
/// An opaque package can be attached once, on the same installation/account.
typedef struct XMMiniProgramPackage XMMiniProgramPackage;
XMMiniProgramPackage *xm_session_take_miniprogram(const XMNativeSession *session, const uint8_t *id, size_t len);
/// 1 attached, 0 temporarily unavailable, 2 invalid. Free the package even on success.
uint8_t xm_session_restore_miniprogram(const XMNativeSession *session, uint64_t generation,
                                      const XMMiniProgramPackage *package);
void xm_miniprogram_package_free(XMMiniProgramPackage *package);
/// Separate, bounded JPEG input; returns an owned delivery receipt.
XMNativeReply xm_session_send_picture(const XMNativeSession *session, const uint8_t *input, size_t len,
                                     const uint8_t *jpeg, size_t jpeg_len);
XMNativeReply xm_session_send_file(const XMNativeSession *session, const uint8_t *input, size_t len,
                                   const uint8_t *contents, size_t contents_len);
/// Verified file bytes on success; null/zero on failure. Free via reply_free.
typedef struct XMFileTransfer XMFileTransfer;
XMFileTransfer *xm_file_transfer_new(void);
void xm_file_transfer_cancel(const XMFileTransfer *transfer);
uint64_t xm_file_transfer_progress(const XMFileTransfer *transfer);
XMNativeReply xm_session_send_file_from_fd(const XMNativeSession *session, const uint8_t *input, size_t len,
                                           int32_t source_fd, int32_t journal_fd, const XMFileTransfer *transfer);
void xm_file_transfer_free(XMFileTransfer *transfer);
/// Foreground preview capability. Zero length means revoked. Never export/cache
/// partial reads as a verified attachment; reads are serialized, <= 512 KiB.
typedef struct XMVideoStream XMVideoStream;
XMVideoStream *xm_session_open_video_stream(const XMNativeSession *owner, const uint8_t *input,
                                            size_t len, const XMFileTransfer *signal);
XMVideoStream *xm_session_open_video_stream_detail(const XMNativeSession *owner, const uint8_t *input,
                                                   size_t len, const XMFileTransfer *signal,
                                                   uint8_t *err_buf, size_t err_cap, size_t *err_len);
uint64_t xm_video_stream_length(const XMVideoStream *stream);
uint8_t xm_video_stream_format(const XMVideoStream *stream);
size_t xm_video_stream_read(const XMVideoStream *stream, uint64_t offset, uint8_t *output,
                            size_t len, const XMFileTransfer *signal);
void xm_video_stream_free(XMVideoStream *stream);
XMNativeReply xm_session_send_original_picture(const XMNativeSession *session, const uint8_t *input, size_t len,
                                               const uint8_t *jpeg, size_t jpeg_len, int32_t source_fd,
                                               int32_t journal_fd, const XMFileTransfer *transfer);
XMNativeReply xm_session_favorite_upload(const XMNativeSession *session, const uint8_t *input,
                                               size_t len, const int32_t *fds, size_t count, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_favorite_into(const XMNativeSession *session, const uint8_t *input,
                                               size_t len, int32_t fd, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_file_into(const XMNativeSession *session, const uint8_t *input, size_t len, int32_t fd, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_video_into(const XMNativeSession *session, const uint8_t *input, size_t len, int32_t fd, const XMFileTransfer *transfer);
/// 0: unavailable; UINT64_MAX: available, no size announced; otherwise exact bytes.
uint64_t xm_original_picture_offer(const uint8_t *input, size_t len);
uint8_t xm_forward_source_eligible(const uint8_t *input, size_t len);
uint64_t xm_media_prefetch_reservation(const uint8_t *input, size_t len);
XMNativeReply xm_session_fetch_picture_preview(const XMNativeSession *session, const uint8_t *input, size_t len,
                                              const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_original_picture_into(const XMNativeSession *session, const uint8_t *input, size_t len,
                                                    int32_t fd, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_file(const XMNativeSession *session, const uint8_t *input, size_t len);
XMNativeReply xm_session_send_video(const XMNativeSession *session, const uint8_t *input, size_t len,
                                    const uint8_t *movie, size_t movie_len,
                                    const uint8_t *poster, size_t poster_len);
XMNativeReply xm_session_send_original_video(const XMNativeSession *session, const uint8_t *input, size_t len,
                                             const uint8_t *movie, size_t movie_len, const uint8_t *poster,
                                             size_t poster_len, int32_t source_fd, int32_t journal_fd,
                                             const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_channels_into(const XMNativeSession *session, const uint8_t *input, size_t len,
                                             int32_t fd, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_moments_into(const XMNativeSession *session, const uint8_t *input, size_t len,
                                           int32_t fd, const XMFileTransfer *transfer);
typedef struct XMMomentsMediaJob XMMomentsMediaJob;
XMMomentsMediaJob *xm_session_prepare_moments_media(const XMNativeSession *session, const uint8_t *input,
                                                   size_t len, XMNativeReply *failure);
XMNativeReply xm_moments_media_job_into(const XMMomentsMediaJob *job, int32_t fd, const XMFileTransfer *transfer);
void xm_moments_media_job_free(XMMomentsMediaJob *job);
/// Publish one Moments post with optional prepared media payloads (0 for text,
/// 1..=9 JPEGs for images, or [mp4, poster_jpeg] for a single video).
XMNativeReply xm_session_publish_moment(const XMNativeSession *session, const uint8_t *control, size_t len,
                                        const uint8_t *const *media_ptrs, const size_t *media_lens,
                                        size_t media_count, const XMFileTransfer *transfer);
XMNativeReply xm_session_fetch_video(const XMNativeSession *session, const uint8_t *input, size_t len);
XMNativeReply xm_session_send_voice(const XMNativeSession *session, const uint8_t *input, size_t len,
                                    const uint8_t *pcm, size_t pcm_len);
XMNativeReply xm_session_fetch_voice(const XMNativeSession *session, const uint8_t *input, size_t len,
                                    const XMFileTransfer *transfer);
/// Decode local SILK to canonical WAVE; release with xm_session_reply_free.
uint8_t xm_is_silk_prefix(const uint8_t *input, size_t len);
XMNativeReply xm_voice_pcm_wav(const uint8_t *input, size_t len);
XMNativeReply xm_decode_imported_silk(const uint8_t *input, size_t len);
XMNativeReply xm_session_send_sticker(const XMNativeSession *session, const uint8_t *input, size_t len,
                                      const uint8_t *gif, size_t gif_len);
/// status: 0 ok, 1 no source, 2 download, 3 integrity, 4 format, 5 canceled, 6 address not approved, 7 expired, 8 busy, 9 timeout.
/// Optional diagnostic: 256 bytes; 32 records [source, stage, result, request, HTTP LE16, elapsed ms LE16].
XMNativeReply xm_session_fetch_sticker(const XMNativeSession *session, const uint8_t *input, size_t len,
                                      const XMFileTransfer *transfer, uint8_t *status,
                                      uint8_t *trace, size_t trace_len);
/// Local only. Returns 1 if the original meets the bridge's outgoing sticker rules.
uint8_t xm_sticker_can_send(const uint8_t *input, size_t len);
XMNativeReply xm_sticker_still_preview(const uint8_t *input, size_t len);
XMNativeReply xm_session_library_sticker(const XMNativeSession *session, const uint8_t *input, size_t len, uint8_t *status, uint8_t *trace, size_t trace_len);
XMNativeReply xm_session_download_sticker_pack(const XMNativeSession *session, const uint8_t *input, size_t len);
XMNativeReply xm_make_sticker(const uint8_t *options, size_t options_len,
                               const uint8_t *source, size_t source_len);
/// Export a cached sticker pack locally. Pass an empty, private read/write descriptor.
XMNativeReply xm_session_save_prepared_sticker(const XMNativeSession *session, const uint8_t *input, size_t len,
                                               const uint8_t *gif, size_t gif_len);
void xm_session_reply_free(XMNativeReply reply);
void xm_session_cancel(const XMNativeSession *session);
uint64_t xm_session_push_foreground(const XMNativeSession *session, uint8_t active);
/// Keep an already-live phone socket, without scheduling new background connections.
uint8_t xm_session_enter_passive_push(const XMNativeSession *session, uint64_t generation);
/// Keep an already-live phone socket, optionally allowing push reconnects under keep-alive.
uint8_t xm_session_enter_passive_push_ex(const XMNativeSession *session, uint64_t generation, uint8_t allow_reconnect);
/// Resume the same live phone socket. Returns zero if a fresh foreground scope is required.
uint8_t xm_session_resume_passive_push(const XMNativeSession *session, uint64_t generation);
/// Accept the current foreground path only: unknown 0, available 1, unavailable 2.
uint8_t xm_session_set_push_network_path(const XMNativeSession *session, uint64_t generation, uint8_t path);
/// Local foreground signal only. The callback must not reenter the bridge.
/// Keep context live until matching removal (null callback) or revocation returns.
typedef void (*XMForegroundWake)(void *context);
uint8_t xm_session_set_push_wake(const XMNativeSession *session, uint64_t generation,
    XMForegroundWake callback, void *context);
/// Zero if unavailable; otherwise 0x80 | state (0-3) | message 0x04 | contact 0x08 | catch-up 0x10.
/// Moments 0x20 | Favorites 0x40 | OpenIM sync 0x100 | OpenIM contacts
/// 0x200 (selector in bits 16...47) | Typing pushes 0x400 | ClawBot sync 0x800 |
/// ClawBot contacts 0x1000. Passive reads retain foreground hints.
uint64_t xm_session_take_push_events(const XMNativeSession *session, uint64_t generation);
/// Publish a committed cursor without consuming queued hints.
uint8_t xm_session_update_push_cursor(const XMNativeSession *session, uint64_t generation,
    const uint8_t *cursor, size_t len);
uint8_t xm_session_set_scene_parked(const XMNativeSession *session, uint8_t parked);
uint8_t xm_session_suspend_for_call_pip(const XMNativeSession *session,
    uint64_t generation, const uint8_t *id, size_t len);
void xm_session_drain_push(const XMNativeSession *session);
void xm_session_free(XMNativeSession *session);
/// One 20 ms frame of mono 16 kHz PCM. No network or microphone in the preview.
#define XM_CALL_AUDIO_SAMPLE_RATE 16000
#define XM_CALL_AUDIO_FRAME_SAMPLES 320
typedef struct XMCallAudioPort XMCallAudioPort;
XMCallAudioPort *xm_session_take_call_audio(const XMNativeSession *session, uint64_t generation,
                                            const uint8_t *id, size_t len);
XMCallAudioPort *xm_call_audio_preview_new(void);
uint8_t xm_call_audio_render(const XMCallAudioPort *port, int16_t *output, size_t count);
uint8_t xm_call_audio_capture(const XMCallAudioPort *port, uint32_t generation, const int16_t *input, size_t count);
uint8_t xm_call_audio_active(const XMCallAudioPort *port);
uint32_t xm_call_audio_capture_generation(const XMCallAudioPort *port);
uint8_t xm_call_audio_set_muted(const XMCallAudioPort *port, uint8_t muted);
void xm_call_audio_stop(const XMCallAudioPort *port);
/// Release only after all render and capture callbacks stop using the port.
void xm_call_audio_free(XMCallAudioPort *port);
/// Receive-only, one call/peer. Frames carry authenticated Annex-B access units.
typedef struct XMCallVideoPort XMCallVideoPort;
typedef struct {
    uint8_t *bytes;
    size_t len;
    uint32_t timestamp_ms;
    uint8_t codec;
    uint8_t orientation;
    uint8_t flags;
} XMCallVideoFrame;
XMCallVideoPort *xm_session_take_call_video(const XMNativeSession *session, uint64_t generation,
                                            const uint8_t *id, size_t len);
XMCallVideoFrame xm_call_video_pop(const XMCallVideoPort *port);
uint8_t xm_call_video_active(const XMCallVideoPort *port);
uint8_t xm_call_video_set_watching(const XMCallVideoPort *port, uint8_t watching);
void xm_call_video_request_keyframe(const XMCallVideoPort *port);
void xm_call_video_resync(const XMCallVideoPort *port);
void xm_call_video_frame_free(XMCallVideoFrame frame);
void xm_call_video_free(XMCallVideoPort *port);
uint8_t xm_call_video_camera_codec(const XMCallVideoPort *port);
uint8_t xm_call_video_camera_request(const XMCallVideoPort *port, uint8_t enabled, uint8_t mic, uint8_t mic_only);
/// 0 unsupported, 1 off, 2 waiting for verified AV, 3 ready, 4 uncertain.
uint8_t xm_call_video_camera_status(const XMCallVideoPort *port);
uint32_t xm_call_video_camera_generation(const XMCallVideoPort *port);
uint8_t xm_call_video_camera_keyframe(const XMCallVideoPort *port, uint32_t generation);
uint64_t xm_call_video_camera_sent_packets(const XMCallVideoPort *port);
uint8_t xm_call_video_camera_frame(const XMCallVideoPort *port, uint32_t generation, uint32_t capture_ms, const uint8_t *bytes, size_t len);
/// Live receive roster. Display tickets expire when a track retires.
typedef struct XMConferenceVideo XMConferenceVideo;
XMConferenceVideo *xm_session_take_conference_video(const XMNativeSession *session, uint64_t generation,
                                                    const uint8_t *id, size_t len);
size_t xm_conference_video_tracks(const XMConferenceVideo *grid, uint32_t *out, size_t capacity);
uint8_t xm_conference_video_set_watching(const XMConferenceVideo *grid, uint32_t ticket);
size_t xm_conference_video_identity(const XMConferenceVideo *grid, uint32_t ticket, uint8_t *out, size_t capacity);
XMCallVideoPort *xm_conference_video_port(const XMConferenceVideo *grid, uint32_t ticket);
uint8_t xm_conference_video_failed(const XMConferenceVideo *grid);
void xm_conference_video_free(XMConferenceVideo *grid);
/// Reproject authenticated data stored by this app, without fetching a page.
size_t xm_reproject_deferred(const uint8_t *input, size_t input_len,
                             const uint8_t *account, size_t account_len,
                             uint8_t *output, size_t capacity);
/// A small, synthetic still for the local demo. No network operations.
size_t xm_demo_picture(uint8_t *output, size_t capacity);
size_t xm_demo_file(uint8_t *output, size_t capacity);
size_t xm_demo_video(uint8_t *output, size_t capacity);
size_t xm_demo_voice(uint8_t *output, size_t capacity);
size_t xm_builtin_sticker(uint8_t index, uint8_t *output, size_t capacity);
#endif
