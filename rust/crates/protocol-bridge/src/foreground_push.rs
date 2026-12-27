//! One notification worker per account handle. Only the foreground opens a
//! socket; passive mode can keep using the already verified one. Push events
//! are hints, not inbox records. Cursor ownership stays with the app's
//! transactional sync, and the worker cannot submit a chat mutation.
use crate::guarded_client::AsyncPushConnectionGuardedExt;
use crate::text_send::TextOutcome;
use serde::Serialize;
use std::{
    ffi::c_void,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::Duration,
};
use tokio::{
    sync::{mpsc, oneshot, watch},
    time::Instant,
};
use wechat_protocol::{
    is_session_rejected,
    media_send::MediaQuote,
    openim::ContactSyncScene,
    push::Notification,
    sticker_send::{StickerChunkSize, StickerSendChunk, STICKER_SEND_CHUNK},
    wire, AsyncPushConnection, NativeClient,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub(crate) enum PushState {
    Starting,
    Listening,
    Reconnecting,
    Polling,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum PushError {
    Inactive,
    Busy,
    InvalidCursor,
    Unavailable,
}

const MESSAGE_EVENT: u64 = 0x04;
const CONTACT_EVENT: u64 = 0x08;
const CATCH_UP_EVENT: u64 = 0x10;
const MOMENTS_EVENT: u64 = 0x20;
const STATE_MASK: u64 = 0x03;
const FAVORITES_EVENT: u64 = 0x40;
// 0x80 is the existing FFI validity flag. Keep the selector and its presence
// in the same atomic word: zero is a valid notified scene.
const OPENIM_SYNC_EVENT: u64 = 0x100;
const OPENIM_CONTACT_EVENT: u64 = 0x200;
const TYPING_PUSH_EVENT: u64 = 0x400;
const CLAWBOT_SYNC_EVENT: u64 = 0x800;
const CLAWBOT_CONTACT_EVENT: u64 = 0x1000;
const OPENIM_SEQUENCE: u64 = (u32::MAX as u64) << 16;
const ALL_EVENTS: u64 = MESSAGE_EVENT
    | CONTACT_EVENT
    | CATCH_UP_EVENT
    | MOMENTS_EVENT
    | FAVORITES_EVENT
    | OPENIM_SYNC_EVENT
    | OPENIM_CONTACT_EVENT
    | TYPING_PUSH_EVENT
    | CLAWBOT_SYNC_EVENT
    | CLAWBOT_CONTACT_EVENT
    | OPENIM_SEQUENCE;

#[derive(Serialize)]
pub(crate) struct Snapshot {
    state: PushState,
    messages_pending: bool,
    contacts_pending: bool,
    catch_up_pending: bool,
    moments_pending: bool,
    favorites_pending: bool,
    openim_sync_pending: bool,
    openim_contact_sequence: Option<u32>,
    typing_pushes_pending: bool,
    clawbot_sync_pending: bool,
    clawbot_contact_pending: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct FallbackHeartbeat {
    pub(crate) messages_pending: bool,
    pub(crate) moments_pending: bool,
    pub(crate) next_seconds: u64,
    #[serde(rename = "openIMSyncPending")]
    pub(crate) open_im_sync_pending: bool,
}

impl From<wire::Heartbeat> for FallbackHeartbeat {
    fn from(beat: wire::Heartbeat) -> Self {
        Self {
            messages_pending: beat.requests_message_sync(),
            moments_pending: beat.requests_moments_sync(),
            open_im_sync_pending: beat.selector & wechat_protocol::openim::OPENIM_SELECTOR != 0,
            next_seconds: u64::from(beat.next_interval).clamp(5, 30),
        }
    }
}

impl Snapshot {
    pub(crate) fn event_bits(self) -> u64 {
        0x80 | (self.state as u64)
            | if self.favorites_pending {
                FAVORITES_EVENT
            } else {
                0
            }
            | if self.openim_sync_pending {
                OPENIM_SYNC_EVENT
            } else {
                0
            }
            | self
                .openim_contact_sequence
                .map_or(0, |n| OPENIM_CONTACT_EVENT | (u64::from(n) << 16))
            | if self.typing_pushes_pending {
                TYPING_PUSH_EVENT
            } else {
                0
            }
            | if self.clawbot_sync_pending {
                CLAWBOT_SYNC_EVENT
            } else {
                0
            }
            | if self.clawbot_contact_pending {
                CLAWBOT_CONTACT_EVENT
            } else {
                0
            }
            | if self.messages_pending {
                MESSAGE_EVENT
            } else {
                0
            }
            | if self.contacts_pending {
                CONTACT_EVENT
            } else {
                0
            }
            | if self.catch_up_pending {
                CATCH_UP_EVENT
            } else {
                0
            }
            | if self.moments_pending {
                MOMENTS_EVENT
            } else {
                0
            }
    }
}

pub(crate) type WakeCallback = unsafe extern "C" fn(*mut c_void);

/// Only the signal crosses the C boundary. The mutex is also the lifetime
/// barrier for the caller's context: clearing waits for a callback in flight.
#[derive(Default)]
struct Wake(Mutex<Option<(WakeCallback, usize)>>);

impl Wake {
    fn set(&self, callback: Option<WakeCallback>, context: usize) -> bool {
        let Ok(mut slot) = self.0.lock() else {
            return false;
        };
        if let Some(callback) = callback {
            if slot.is_some() || context == 0 {
                return false;
            }
            *slot = Some((callback, context));
        } else if slot.is_some_and(|(_, registered)| registered == context) {
            *slot = None;
        }
        true
    }

    fn signal(&self) {
        if let Ok(slot) = self.0.lock() {
            if let Some((callback, context)) = *slot {
                // The C caller keeps the context alive until clear/revocation
                // returns and its callback must not call back into this bridge.
                unsafe { callback(context as *mut c_void) };
            }
        }
    }

    fn clear(&self) {
        if let Ok(mut slot) = self.0.lock() {
            *slot = None;
        }
    }
}

// A new notice during a paged read belongs to the next drain. Keep its
// sequence separate, including a valid zero, and never share it across feeds.
#[derive(Default)]
struct ContactNotices {
    pending: Option<u32>,
    active: Option<u32>,
}

impl ContactNotices {
    fn begin(&mut self, continuation: bool) -> (ContactSyncScene, u64) {
        if continuation {
            return (
                ContactSyncScene::Continuation,
                u64::from(self.active.unwrap_or_default()),
            );
        }
        self.active = self.pending.take();
        match self.active {
            Some(n) => (ContactSyncScene::Notified, u64::from(n)),
            None => (ContactSyncScene::Login, 0),
        }
    }

    fn retry(&mut self) {
        if self.pending.is_none() {
            self.pending = self.active;
        }
    }
}

struct Feed {
    contacts: Mutex<ContactNotices>,
    cursor: Mutex<Vec<u8>>,
    events: AtomicU64,
    typing_dirty: Arc<AtomicBool>,
    typing_pushes: Mutex<std::collections::VecDeque<wechat_protocol::typing::TypingStatusPush>>,
    wake: Arc<Wake>,
}

impl Feed {
    fn new(cursor: Vec<u8>, wake: Arc<Wake>) -> Self {
        Self {
            contacts: Mutex::default(),
            cursor: Mutex::new(cursor),
            events: AtomicU64::new(PushState::Starting as u64),
            typing_dirty: Arc::new(AtomicBool::new(false)),
            typing_pushes: Mutex::default(),
            wake,
        }
    }

    fn publish(&self, state: PushState, events: u64) {
        #[allow(deprecated)]
        let previous = self
            .events
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |previous| {
                Some((previous & !STATE_MASK) | state as u64 | events)
            })
            .expect("push state update always succeeds");
        if previous & STATE_MASK != state as u64 || previous & events != events {
            self.wake.signal();
        }
    }

    fn update(&self, state: PushState) {
        self.publish(state, 0);
    }

    fn listening(&self) {
        // A new socket needs a baseline read, not a live-message notification.
        self.publish(PushState::Listening, CATCH_UP_EVENT | CONTACT_EVENT);
    }

    fn is_listening(&self) -> bool {
        self.events.load(Ordering::Acquire) & STATE_MASK == PushState::Listening as u64
    }

    fn set_cursor(&self, cursor: Vec<u8>) -> Result<(), PushError> {
        *self.cursor.lock().map_err(|_| PushError::Unavailable)? = cursor;
        Ok(())
    }

    fn snapshot(&self, cursor: Option<Vec<u8>>, passive: bool) -> Result<Snapshot, PushError> {
        if let Some(cursor) = cursor {
            self.set_cursor(cursor)?;
        }
        let mask = if passive {
            MESSAGE_EVENT | MOMENTS_EVENT
        } else {
            ALL_EVENTS
        };
        let previous = self.events.fetch_and(!mask, Ordering::AcqRel);
        let state = match previous & STATE_MASK {
            kind if kind == PushState::Listening as u64 => PushState::Listening,
            kind if kind == PushState::Reconnecting as u64 => PushState::Reconnecting,
            kind if kind == PushState::Polling as u64 => PushState::Polling,
            _ => PushState::Starting,
        };
        Ok(Snapshot {
            state,
            messages_pending: previous & mask & MESSAGE_EVENT != 0,
            contacts_pending: previous & mask & CONTACT_EVENT != 0,
            catch_up_pending: previous & mask & CATCH_UP_EVENT != 0,
            moments_pending: previous & mask & MOMENTS_EVENT != 0,
            favorites_pending: previous & mask & FAVORITES_EVENT != 0,
            openim_sync_pending: previous & mask & OPENIM_SYNC_EVENT != 0,
            openim_contact_sequence: (previous & mask & OPENIM_CONTACT_EVENT != 0)
                .then_some((previous >> 16) as u32),
            typing_pushes_pending: previous & mask & TYPING_PUSH_EVENT != 0,
            clawbot_sync_pending: previous & mask & CLAWBOT_SYNC_EVENT != 0,
            clawbot_contact_pending: previous & mask & CLAWBOT_CONTACT_EVENT != 0,
        })
    }

    fn record_typing_pushes(&self, pushes: Vec<wechat_protocol::typing::TypingStatusPush>) {
        let mut added = false;
        if let Ok(mut queue) = self.typing_pushes.lock() {
            for push in pushes {
                if push.sender.is_empty()
                    || push.sender.len() > 256
                    || push.sender.chars().any(char::is_control)
                {
                    continue;
                }
                if queue.len() >= 32 {
                    queue.pop_front();
                }
                queue.push_back(push);
                added = true;
            }
        }
        if added {
            self.event(TYPING_PUSH_EVENT);
        }
    }

    fn event(&self, bit: u64) {
        if self.events.fetch_or(bit, Ordering::AcqRel) & bit == 0 {
            self.wake.signal();
        }
    }

    fn hint(&self) {
        self.event(MESSAGE_EVENT);
    }

    fn observe_heartbeat(&self, beat: &wire::Heartbeat) {
        if beat.requests_message_sync() {
            self.hint();
        }
        if beat.requests_moments_sync() {
            self.event(MOMENTS_EVENT);
        }
        if beat.selector & wechat_protocol::openim::OPENIM_SELECTOR != 0 {
            self.event(OPENIM_SYNC_EVENT);
        }
    }

    fn observe(&self, notice: Notification) {
        if notice.requests_message_sync() {
            self.hint();
        }
        if notice.requests_moments_sync() {
            self.event(MOMENTS_EVENT);
        }
        if notice.is_favorites_notice() {
            self.event(FAVORITES_EVENT);
        }
        if notice.is_typing_ticket_notice() {
            self.typing_dirty.store(true, Ordering::Release);
        }
        if notice.is_openim_sync_notice() {
            self.event(OPENIM_SYNC_EVENT);
        }
        if notice.is_clawbot_notice() {
            self.event(CLAWBOT_SYNC_EVENT);
        }
        if notice.is_clawbot_contact_notice() {
            self.event(CLAWBOT_CONTACT_EVENT);
        }
        if notice.is_openim_contact_notice() {
            let prior = self
                .events
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |old| {
                    let sequence = if notice.selector == 0 {
                        old & OPENIM_SEQUENCE
                    } else {
                        u64::from(notice.selector) << 16
                    };
                    Some(old & !OPENIM_SEQUENCE | OPENIM_CONTACT_EVENT | sequence)
                })
                .expect("openim notice always queued");
            if prior & OPENIM_CONTACT_EVENT == 0 {
                self.wake.signal();
            }
        }
        if notice.is_contact_notice() {
            if let Ok(mut contacts) = self.contacts.lock() {
                if notice.selector != 0 || contacts.pending.is_none() {
                    contacts.pending = Some(notice.selector);
                }
            }
            self.event(CONTACT_EVENT);
        }
    }

    fn cursor(&self) -> anyhow::Result<Vec<u8>> {
        Ok(self
            .cursor
            .lock()
            .map_err(|_| anyhow::anyhow!("Push cursor unavailable"))?
            .clone())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum NetworkPath {
    Unknown,
    Available,
    Unavailable,
}

impl NetworkPath {
    pub(crate) fn from_ffi(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Unknown),
            1 => Some(Self::Available),
            2 => Some(Self::Unavailable),
            _ => None,
        }
    }
}

#[derive(Clone)]
struct Scope {
    generation: u64,
    allowed: Arc<AtomicBool>,
    passive: Arc<AtomicBool>,
    passive_reconnect: Arc<AtomicBool>,
    call_allowed: Arc<AtomicBool>,
    network: watch::Sender<NetworkPath>,
    stop: watch::Sender<bool>,
    wake: Arc<Wake>,
    started_at: Option<u64>,
}

impl Scope {
    fn revoke(&self) {
        self.call_allowed.store(false, Ordering::Release);
        self.suspend_feed();
    }

    fn suspend_feed(&self) {
        self.allowed.store(false, Ordering::Release);
        self.stop.send_replace(true);
        self.wake.clear();
    }
}

struct Worker {
    generation: u64,
    allowed: Arc<AtomicBool>,
    feed: Arc<Feed>,
    pages: mpsc::Sender<PageRequest>,
    stickers: mpsc::Sender<StickerRequest>,
    typing: mpsc::Sender<TypingRequest>,
    thread: JoinHandle<()>,
}

struct PageRequest {
    cursor: Vec<u8>,
    reply: oneshot::Sender<wire::SyncBatch>,
}

struct StickerRequest {
    recipient: String,
    client_id: String,
    gif: Vec<u8>,
    quote: Option<MediaQuote>,
    reply: oneshot::Sender<Option<TextOutcome>>,
}

struct TypingRequest {
    status: wechat_protocol::typing::TypingStatus,
    receiver: String,
    ticket: Vec<u8>,
    reply: oneshot::Sender<anyhow::Result<()>>,
}

#[derive(Default)]
struct Gate {
    generation: u64,
    scope: Option<Scope>,
    worker: Option<Worker>,
    picture_in_picture: Option<String>,
}

#[derive(Default)]
pub(crate) struct Foreground(Mutex<Gate>);

fn valid_cursor(cursor: &[u8]) -> bool {
    cursor.len() <= crate::MAX_CURSOR && (cursor.is_empty() || wire::decode_cursor(cursor).is_ok())
}

impl Foreground {
    /// Create a fresh foreground scope without any network I/O.
    pub(crate) fn enable(&self) -> Option<u64> {
        let mut gate = self.0.lock().ok()?;
        let was_picture_in_picture = gate.picture_in_picture.take().is_some();
        if let Some(scope) = gate.scope.as_mut() {
            if was_picture_in_picture {
                scope.allowed = Arc::new(AtomicBool::new(true));
                scope.passive = Arc::new(AtomicBool::new(false));
                scope.passive_reconnect = Arc::new(AtomicBool::new(false));
                scope.network = watch::channel(NetworkPath::Unknown).0;
                scope.stop = watch::channel(false).0;
                scope.wake = Arc::new(Wake::default());
                scope.started_at = crate::call_notifications::unix_seconds();
            }
            return Some(scope.generation);
        }
        gate.generation = gate.generation.checked_add(1)?;
        let generation = gate.generation;
        let (stop, _) = watch::channel(false);
        gate.scope = Some(Scope {
            generation,
            allowed: Arc::new(AtomicBool::new(true)),
            passive: Arc::new(AtomicBool::new(false)),
            passive_reconnect: Arc::new(AtomicBool::new(false)),
            call_allowed: Arc::new(AtomicBool::new(true)),
            network: watch::channel(NetworkPath::Unknown).0,
            stop,
            wake: Arc::new(Wake::default()),
            started_at: crate::call_notifications::unix_seconds(),
        });
        Some(generation)
    }

    pub(crate) fn disable(&self) {
        if let Ok(mut gate) = self.0.lock() {
            gate.picture_in_picture = None;
            if let Some(scope) = gate.scope.take() {
                scope.revoke();
            }
        }
    }

    pub(crate) fn suspend_for_picture_in_picture(&self, generation: u64, id: &str) -> bool {
        let Ok(mut gate) = self.0.lock() else {
            return false;
        };
        if let Some(current) = gate.picture_in_picture.as_deref() {
            return current == id
                && gate
                    .scope
                    .as_ref()
                    .is_some_and(|s| s.generation == generation);
        }
        let Some(scope) = gate
            .scope
            .as_ref()
            .filter(|scope| scope.generation == generation)
        else {
            return false;
        };
        scope.suspend_feed();
        gate.picture_in_picture = Some(id.into());
        true
    }

    pub(crate) fn call_only(&self) -> bool {
        self.0
            .lock()
            .map_or(true, |gate| gate.picture_in_picture.is_some())
    }

    pub(crate) fn launch_call_permit(&self, generation: u64) -> Option<Arc<AtomicBool>> {
        self.interactive_permit(generation)
            .map(|(_, active)| active)
    }

    /// Both tokens are required for interactive media: picture-in-picture
    /// revokes the feed, and passive push revokes the foreground-only token.
    pub(crate) fn interactive_permit(
        &self,
        generation: u64,
    ) -> Option<(Arc<AtomicBool>, Arc<AtomicBool>)> {
        let gate = self.0.lock().ok()?;
        let scope = gate
            .scope
            .as_ref()
            .filter(|scope| scope.generation == generation)?;
        (gate.picture_in_picture.is_none()
            && scope.allowed.load(Ordering::Acquire)
            && !scope.passive.load(Ordering::Acquire)
            && scope.call_allowed.load(Ordering::Acquire))
        .then(|| (scope.allowed.clone(), scope.call_allowed.clone()))
    }

    pub(crate) fn may_observe_call(&self, generation: u64, id: &str) -> bool {
        self.0.lock().is_ok_and(|gate| {
            gate.scope.as_ref().is_some_and(|scope| {
                scope.generation == generation
                    && scope.call_allowed.load(Ordering::Acquire)
                    && gate
                        .picture_in_picture
                        .as_deref()
                        .is_none_or(|current| current == id)
            })
        })
    }

    /// Join only a revoked worker, off the UI thread, before a new account
    /// handle can be published. The worker has already been told to stop.
    pub(crate) fn await_stopped(&self) {
        let worker = match self.0.lock() {
            Ok(mut gate) if gate.scope.is_none() => gate.worker.take(),
            _ => None,
        };
        if let Some(worker) = worker {
            let _ = worker.thread.join();
        }
    }

    pub(crate) fn permit(&self, generation: u64) -> Option<Arc<AtomicBool>> {
        self.sync_permit(generation).map(|(allowed, _)| allowed)
    }

    pub(crate) fn contact_page(
        &self,
        scope: &Arc<AtomicBool>,
        continuation: bool,
    ) -> Option<(ContactSyncScene, u64)> {
        let gate = self.0.lock().ok()?;
        match gate
            .worker
            .as_ref()
            .filter(|w| Arc::ptr_eq(&w.allowed, scope))
        {
            Some(worker) => Some(worker.feed.contacts.lock().ok()?.begin(continuation)),
            None => Some(ContactNotices::default().begin(continuation)),
        }
    }

    pub(crate) fn retry_contact_page(&self, scope: &Arc<AtomicBool>) {
        if let Ok(gate) = self.0.lock() {
            if let Some(worker) = gate
                .worker
                .as_ref()
                .filter(|w| Arc::ptr_eq(&w.allowed, scope))
            {
                if let Ok(mut notices) = worker.feed.contacts.lock() {
                    notices.retry();
                }
            }
        }
    }

    pub(crate) fn heartbeat_scope(
        &self,
        generation: u64,
    ) -> Option<(Arc<AtomicBool>, watch::Receiver<bool>, bool)> {
        let gate = self.0.lock().ok()?;
        let scope = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && s.allowed.load(Ordering::Acquire)
                && !s.passive.load(Ordering::Acquire)
        })?;
        let listening = gate.worker.as_ref().is_some_and(|worker| {
            Arc::ptr_eq(&worker.allowed, &scope.allowed)
                && !worker.thread.is_finished()
                && worker.feed.is_listening()
        });
        Some((scope.allowed.clone(), scope.stop.subscribe(), listening))
    }

    /// Admit only the existing, successfully connected chat socket. No wake
    /// extension, new connection or short-link work is granted by this mode.
    #[cfg(test)]
    pub(crate) fn enter_passive(&self, generation: u64) -> bool {
        self.enter_passive_with_reconnect(generation, false)
    }

    /// Enter passive push mode, optionally permitting bounded push-socket
    /// reconnects when the iOS host maintains an explicit background keep-alive.
    pub(crate) fn enter_passive_with_reconnect(
        &self,
        generation: u64,
        allow_reconnect: bool,
    ) -> bool {
        self.0.lock().is_ok_and(|gate| {
            let Some(scope) = gate
                .scope
                .as_ref()
                .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))
            else {
                return false;
            };
            if !gate.worker.as_ref().is_some_and(|w| {
                Arc::ptr_eq(&w.allowed, &scope.allowed)
                    && !w.thread.is_finished()
                    && w.feed.is_listening()
            }) {
                return false;
            }
            scope.call_allowed.store(false, Ordering::Release);
            scope
                .passive_reconnect
                .store(allow_reconnect, Ordering::Release);
            scope.passive.store(true, Ordering::Release);
            scope.network.send_replace(NetworkPath::Unknown);
            true
        })
    }

    /// Resume exactly the worker admitted into passive mode, if still usable.
    /// No I/O here: a guarded catch-up proves the socket on return to foreground.
    pub(crate) fn resume_passive(&self, generation: u64) -> bool {
        let Ok(mut gate) = self.0.lock() else {
            return false;
        };
        let Some(scope) = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && s.allowed.load(Ordering::Acquire)
                && s.passive.load(Ordering::Acquire)
                && gate.picture_in_picture.is_none()
        }) else {
            return false;
        };
        if !gate.worker.as_ref().is_some_and(|w| {
            w.generation == generation
                && Arc::ptr_eq(&w.allowed, &scope.allowed)
                && !w.thread.is_finished()
                && w.feed.is_listening()
        }) {
            return false;
        }
        let Some(scope) = gate.scope.as_mut() else {
            return false;
        };
        scope.started_at = crate::call_notifications::unix_seconds();
        scope.call_allowed = Arc::new(AtomicBool::new(true));
        scope.passive_reconnect.store(false, Ordering::Release);
        scope.passive.store(false, Ordering::Release);
        true
    }

    pub(crate) fn passive_permit(&self, generation: u64) -> Option<Arc<AtomicBool>> {
        let gate = self.0.lock().ok()?;
        let scope = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && s.allowed.load(Ordering::Acquire)
                && s.passive.load(Ordering::Acquire)
        })?;
        Some(scope.allowed.clone())
    }

    pub(crate) fn is_passive(&self) -> bool {
        self.0.lock().map_or(true, |gate| {
            gate.scope
                .as_ref()
                .is_some_and(|s| s.passive.load(Ordering::Acquire))
        })
    }

    pub(crate) fn sync_permit(&self, generation: u64) -> Option<(Arc<AtomicBool>, Option<u64>)> {
        let gate = self.0.lock().ok()?;
        let scope = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && s.allowed.load(Ordering::Acquire)
                && !s.passive.load(Ordering::Acquire)
        })?;
        Some((scope.allowed.clone(), scope.started_at))
    }

    pub(crate) fn set_network_path(&self, generation: u64, path: NetworkPath) -> bool {
        self.0.lock().is_ok_and(|gate| {
            gate.scope.as_ref().is_some_and(|scope| {
                if scope.generation != generation
                    || !scope.allowed.load(Ordering::Acquire)
                    || scope.passive.load(Ordering::Acquire)
                {
                    return false;
                }
                scope.network.send_if_modified(|current| {
                    if *current == path {
                        return false;
                    }
                    *current = path;
                    true
                });
                true
            })
        })
    }

    pub(crate) fn set_wake(
        &self,
        generation: u64,
        callback: Option<WakeCallback>,
        context: usize,
    ) -> bool {
        self.0.lock().is_ok_and(|gate| {
            gate.scope.as_ref().is_some_and(|scope| {
                scope.generation == generation
                    && scope.allowed.load(Ordering::Acquire)
                    && scope.wake.set(callback, context)
            })
        })
    }

    /// An old worker must exit before a new foreground socket may open.
    pub(crate) fn start(
        &self,
        generation: u64,
        cursor: Vec<u8>,
        client: NativeClient,
        owner_allowed: Arc<AtomicBool>,
    ) -> Result<(), PushError> {
        if !valid_cursor(&cursor) {
            return Err(PushError::InvalidCursor);
        }
        let mut gate = self.0.lock().map_err(|_| PushError::Unavailable)?;
        let scope = gate
            .scope
            .as_ref()
            .filter(|s| {
                s.generation == generation
                    && s.allowed.load(Ordering::Acquire)
                    && !s.passive.load(Ordering::Acquire)
                    && owner_allowed.load(Ordering::Acquire)
            })
            .ok_or(PushError::Inactive)?
            .clone();
        if let Some(worker) = gate.worker.as_ref() {
            if Arc::ptr_eq(&worker.allowed, &scope.allowed) {
                return Ok(());
            }
            if !worker.thread.is_finished() {
                return Err(PushError::Busy);
            }
        }
        if let Some(prior) = gate.worker.take() {
            let _ = prior.thread.join();
        }
        let feed = Arc::new(Feed::new(cursor, scope.wake.clone()));
        let target = feed.clone();
        let (pages, mut requests) = mpsc::channel(1);
        let (stickers, mut sticker_requests) = mpsc::channel(1);
        let (typing, mut typing_requests) = mpsc::channel(4);
        let mut stopped = scope.stop.subscribe();
        let mut network = scope.network.subscribe();
        let permission = scope.allowed.clone();
        let thread = thread::Builder::new()
            .name("xiaomei-foreground-push".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    target.update(PushState::Polling);
                    return;
                };
                let current = || {
                    scope.allowed.load(Ordering::Acquire) && owner_allowed.load(Ordering::Acquire)
                };
                if !current() || *stopped.borrow() {
                    return;
                }
                runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = stopped.changed() => {}
                        () = run(&client, &target, current, &scope.passive, &scope.passive_reconnect, &mut network, &mut requests, &mut sticker_requests, &mut typing_requests) => {}
                    }
                });
            })
            .map_err(|_| PushError::Unavailable)?;
        gate.worker = Some(Worker {
            generation,
            allowed: permission,
            feed,
            pages,
            stickers,
            typing,
            thread,
        });
        Ok(())
    }

    /// Request one page on the already-associated socket. The caller retains
    /// ownership of the cursor and can fall back to the authenticated short link.
    pub(crate) async fn sync_page(
        &self,
        generation: u64,
        cursor: &[u8],
    ) -> Option<wire::SyncBatch> {
        if !valid_cursor(cursor) {
            return None;
        }
        let (reply, result) = oneshot::channel();
        {
            let gate = self.0.lock().ok()?;
            let scope = gate
                .scope
                .as_ref()
                .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))?;
            let worker = gate.worker.as_ref().filter(|w| {
                w.generation == generation
                    && Arc::ptr_eq(&w.allowed, &scope.allowed)
                    && w.feed.is_listening()
            })?;
            worker
                .pages
                .try_send(PageRequest {
                    cursor: cursor.to_vec(),
                    reply,
                })
                .ok()?;
        }
        tokio::time::timeout(Duration::from_secs(15), result)
            .await
            .ok()?
            .ok()
    }

    /// Prefer the live foreground link. None is returned only when the
    /// operation was not submitted, so the caller can fall back once.
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) async fn send_sticker(
        &self,
        recipient: &str,
        client_id: &str,
        gif: &[u8],
    ) -> Option<TextOutcome> {
        self.send_sticker_with_quote(recipient, client_id, gif, None)
            .await
    }

    pub(crate) async fn send_sticker_with_quote(
        &self,
        recipient: &str,
        client_id: &str,
        gif: &[u8],
        quote: Option<MediaQuote>,
    ) -> Option<TextOutcome> {
        let (reply, result) = oneshot::channel();
        {
            let gate = self.0.lock().ok()?;
            let scope = gate.scope.as_ref().filter(|scope| {
                scope.allowed.load(Ordering::Acquire) && !scope.passive.load(Ordering::Acquire)
            })?;
            let worker = gate.worker.as_ref().filter(|worker| {
                worker.generation == scope.generation
                    && Arc::ptr_eq(&worker.allowed, &scope.allowed)
                    && worker.feed.is_listening()
            })?;
            worker
                .stickers
                .try_send(StickerRequest {
                    recipient: recipient.into(),
                    client_id: client_id.into(),
                    gif: gif.to_vec(),
                    quote,
                    reply,
                })
                .ok()?;
        }
        match tokio::time::timeout(Duration::from_secs(60), result).await {
            Ok(Ok(reply)) => reply,
            // An admitted request whose outcome was lost is never replayed.
            _ => Some(TextOutcome::NeedsReview),
        }
    }

    pub(crate) fn is_listening(&self, generation: u64) -> bool {
        let Ok(gate) = self.0.lock() else {
            return false;
        };
        let Some(scope) = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && s.allowed.load(Ordering::Acquire)
                && !s.passive.load(Ordering::Acquire)
        }) else {
            return false;
        };
        gate.worker.as_ref().is_some_and(|w| {
            w.generation == generation
                && Arc::ptr_eq(&w.allowed, &scope.allowed)
                && !w.thread.is_finished()
                && w.feed.is_listening()
        })
    }

    pub(crate) fn take_typing_ticket_dirty(&self, generation: u64) -> bool {
        let Ok(gate) = self.0.lock() else {
            return false;
        };
        let Some(scope) = gate
            .scope
            .as_ref()
            .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))
        else {
            return false;
        };
        gate.worker
            .as_ref()
            .filter(|w| w.generation == generation && Arc::ptr_eq(&w.allowed, &scope.allowed))
            .is_some_and(|w| w.feed.typing_dirty.swap(false, Ordering::AcqRel))
    }

    pub(crate) async fn send_typing(
        &self,
        generation: u64,
        status: wechat_protocol::typing::TypingStatus,
        receiver: &str,
        ticket: &[u8],
    ) -> Option<anyhow::Result<()>> {
        let (reply, result) = oneshot::channel();
        {
            let gate = self.0.lock().ok()?;
            let scope = gate.scope.as_ref().filter(|s| {
                s.generation == generation
                    && gate.picture_in_picture.is_none()
                    && s.allowed.load(Ordering::Acquire)
                    && !s.passive.load(Ordering::Acquire)
                    && s.call_allowed.load(Ordering::Acquire)
            })?;
            let worker = gate.worker.as_ref().filter(|w| {
                w.generation == generation
                    && Arc::ptr_eq(&w.allowed, &scope.allowed)
                    && !w.thread.is_finished()
                    && w.feed.is_listening()
            })?;
            worker
                .typing
                .try_send(TypingRequest {
                    status,
                    receiver: receiver.to_owned(),
                    ticket: ticket.to_vec(),
                    reply,
                })
                .ok()?;
        }
        tokio::time::timeout(Duration::from_secs(3), result)
            .await
            .ok()?
            .ok()
    }

    pub(crate) fn take_typing_pushes(
        &self,
        generation: u64,
    ) -> Vec<wechat_protocol::typing::TypingStatusPush> {
        let Ok(gate) = self.0.lock() else {
            return Vec::new();
        };
        let Some(scope) = gate.scope.as_ref().filter(|s| {
            s.generation == generation
                && gate.picture_in_picture.is_none()
                && s.allowed.load(Ordering::Acquire)
                && !s.passive.load(Ordering::Acquire)
        }) else {
            return Vec::new();
        };
        let Some(worker) = gate
            .worker
            .as_ref()
            .filter(|w| w.generation == generation && Arc::ptr_eq(&w.allowed, &scope.allowed))
        else {
            return Vec::new();
        };
        worker
            .feed
            .typing_pushes
            .lock()
            .map(|mut queue| queue.drain(..).collect())
            .unwrap_or_default()
    }

    pub(crate) fn snapshot(&self, generation: u64, cursor: Vec<u8>) -> Result<Snapshot, PushError> {
        if !valid_cursor(&cursor) {
            return Err(PushError::InvalidCursor);
        }
        self.read_snapshot(generation, Some(cursor))
    }

    pub(crate) fn take_events(&self, generation: u64) -> Result<Snapshot, PushError> {
        self.read_snapshot(generation, None)
    }

    fn read_snapshot(
        &self,
        generation: u64,
        cursor: Option<Vec<u8>>,
    ) -> Result<Snapshot, PushError> {
        let gate = self.0.lock().map_err(|_| PushError::Unavailable)?;
        let scope = gate
            .scope
            .as_ref()
            .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))
            .ok_or(PushError::Inactive)?;
        let worker = gate
            .worker
            .as_ref()
            .filter(|w| w.generation == generation && Arc::ptr_eq(&w.allowed, &scope.allowed))
            .ok_or(PushError::Inactive)?;
        let mut result = worker
            .feed
            .snapshot(cursor, scope.passive.load(Ordering::Acquire))?;
        if worker.thread.is_finished() {
            result.state = PushState::Polling;
        }
        Ok(result)
    }

    pub(crate) fn set_cursor(&self, generation: u64, cursor: Vec<u8>) -> Result<(), PushError> {
        if !valid_cursor(&cursor) {
            return Err(PushError::InvalidCursor);
        }
        let gate = self.0.lock().map_err(|_| PushError::Unavailable)?;
        let scope = gate
            .scope
            .as_ref()
            .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))
            .ok_or(PushError::Inactive)?;
        let worker = gate
            .worker
            .as_ref()
            .filter(|w| Arc::ptr_eq(&w.allowed, &scope.allowed))
            .ok_or(PushError::Inactive)?;
        worker.feed.set_cursor(cursor)
    }
}

impl Drop for Foreground {
    fn drop(&mut self) {
        let gate = self.0.get_mut().unwrap_or_else(|error| error.into_inner());
        if let Some(scope) = gate.scope.take() {
            scope.revoke();
        }
        if let Some(worker) = gate.worker.take() {
            let _ = worker.thread.join();
        }
    }
}

struct ReconnectPlan {
    next_seconds: u64,
    fast_spent: bool,
}

impl Default for ReconnectPlan {
    fn default() -> Self {
        Self {
            next_seconds: 5,
            fast_spent: false,
        }
    }
}

impl ReconnectPlan {
    fn fast_delay(
        &mut self,
        verified_for: Option<Duration>,
        path: NetworkPath,
        entropy: u16,
    ) -> Option<Duration> {
        if verified_for.is_some_and(|elapsed| elapsed >= Duration::from_secs(30)) {
            *self = Self::default();
        }
        if verified_for.is_none() || path != NetworkPath::Available || self.fast_spent {
            return None;
        }
        self.fast_spent = true;
        self.next_seconds = 5;
        Some(Duration::from_millis(1_000 + u64::from(entropy) % 1_001))
    }

    fn next_normal(&mut self, entropy: u16) -> Duration {
        let seconds = self.next_seconds;
        self.next_seconds = (seconds * 2).min(60);
        // Retain jitter even at the cap without exceeding 60 seconds.
        let floor = if seconds == 60 {
            59_500
        } else {
            seconds * 1_000
        };
        Duration::from_millis(floor + u64::from(entropy) % 501)
    }
}

fn reconnect_entropy() -> u16 {
    wechat_protocol::crypto::random::<2>()
        .map(u16::from_ne_bytes)
        .unwrap_or(250)
}

async fn wait_fast_reconnect(network: &mut watch::Receiver<NetworkPath>, delay: Duration) -> bool {
    let timer_expired = tokio::select! {
        biased;
        _ = network.wait_for(|path| *path != NetworkPath::Available) => false,
        _ = tokio::time::sleep(delay) => true,
    };
    timer_expired && *network.borrow() == NetworkPath::Available
}

#[allow(clippy::too_many_arguments)]
async fn run(
    client: &NativeClient,
    feed: &Feed,
    current: impl Fn() -> bool,
    passive: &AtomicBool,
    passive_reconnect: &AtomicBool,
    network: &mut watch::Receiver<NetworkPath>,
    requests: &mut mpsc::Receiver<PageRequest>,
    sticker_requests: &mut mpsc::Receiver<StickerRequest>,
    typing_requests: &mut mpsc::Receiver<TypingRequest>,
) {
    let mut reconnect = ReconnectPlan::default();
    let permit = || {
        anyhow::ensure!(current(), "Foreground notification scope ended");
        Ok(())
    };
    while current()
        && (!passive.load(Ordering::Acquire) || passive_reconnect.load(Ordering::Acquire))
    {
        if *network.borrow() == NetworkPath::Unavailable {
            if network
                .wait_for(|path| *path != NetworkPath::Unavailable)
                .await
                .is_err()
            {
                return;
            }
            continue;
        }
        let mut connected_at = None;
        let result = async {
            permit()?;
            let mut link = client.open_push_connection().await?;
            permit()?;
            let beat = link.heartbeat_guarded(&feed.cursor()?, permit).await?;
            permit()?;
            connected_at = Some(Instant::now());
            feed.listening();
            feed.observe_heartbeat(&beat);
            let mut next = Instant::now() + heartbeat_interval(beat);
            let mut scene = 6;
            loop {
                permit()?;
                if let Ok(PageRequest { cursor, mut reply }) = requests.try_recv() {
                    if reply.is_closed() {
                        continue;
                    }
                    // A timed-out in-flight request invalidates this socket:
                    // never let a later RPC consume its late response.
                    let page = tokio::select! {
                        biased;
                        _ = reply.closed() => anyhow::bail!("Foreground page request ended"),
                        result = link.sync_guarded(&cursor, scene, permit) => result?,
                    };
                    permit()?;
                    if !page.continuation {
                        scene = 6;
                    }
                    let _ = reply.send(page);
                    continue;
                }
                if let Ok(request) = sticker_requests.try_recv() {
                    submit_sticker(&mut link, request, || {
                        current() && !passive.load(Ordering::Acquire)
                    })
                    .await?;
                    continue;
                }
                if let Ok(request) = typing_requests.try_recv() {
                    if request.reply.is_closed() || !current() || passive.load(Ordering::Acquire) {
                        continue;
                    }
                    match link
                        .send_typing(request.status, &request.receiver, &request.ticket)
                        .await
                    {
                        Ok(_seq) => {
                            let _ = request.reply.send(Ok(()));
                        }
                        Err(err) => {
                            let fatal = !err.is::<wechat_protocol::NativeRequestNotSubmitted>();
                            let disconnect = fatal
                                .then(|| anyhow::anyhow!("Foreground typing write failed: {err}"));
                            let _ = request.reply.send(Err(err));
                            if let Some(disconnect) = disconnect {
                                return Err(disconnect);
                            }
                        }
                    }
                    continue;
                }
                // Keep the same server-scheduled heartbeat on the existing
                // socket in passive mode. Only the outer loop can reconnect.
                let remaining = next.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    let beat = link.heartbeat_guarded(&feed.cursor()?, permit).await?;
                    permit()?;
                    if beat.requests_message_sync() && scene == 6 {
                        scene = 7;
                    }
                    feed.observe_heartbeat(&beat);
                    next = Instant::now() + heartbeat_interval(beat);
                } else if let Some(hint) = link.poll(remaining.min(Duration::from_secs(1))).await? {
                    permit()?;
                    if hint.requests_message_sync() {
                        scene = 1;
                    }
                    if hint.is_typing_push_notice() {
                        feed.record_typing_pushes(link.take_typing_pushes());
                    }
                    feed.observe(hint);
                }
            }
            #[allow(unreachable_code)]
            Ok::<(), anyhow::Error>(())
        }
        .await;
        if !current() {
            return;
        }
        let is_passive = passive.load(Ordering::Acquire);
        if is_passive && !passive_reconnect.load(Ordering::Acquire) {
            feed.update(PushState::Polling);
            return;
        }
        if result.as_ref().is_err_and(is_session_rejected) {
            // A long-link rejection ends this worker, not the foreground
            // generation. The account's guarded short-link sync can still
            // reconcile messages and verify whether authorization is valid.
            feed.update(PushState::Polling);
            return;
        }
        feed.update(PushState::Reconnecting);
        if is_passive {
            let delay = reconnect
                .next_normal(reconnect_entropy())
                .max(Duration::from_secs(10));
            tokio::time::sleep(delay).await;
            continue;
        }
        let path = *network.borrow();
        if let Some(delay) = reconnect.fast_delay(
            connected_at.map(|since| since.elapsed()),
            path,
            reconnect_entropy(),
        ) {
            if wait_fast_reconnect(network, delay).await {
                continue;
            }
        }
        tokio::time::sleep(reconnect.next_normal(reconnect_entropy())).await;
    }
}

async fn submit_sticker(
    link: &mut AsyncPushConnection,
    request: StickerRequest,
    current: impl Fn() -> bool,
) -> anyhow::Result<()> {
    let StickerRequest {
        recipient,
        client_id,
        gif,
        quote,
        mut reply,
    } = request;
    if reply.is_closed() {
        return Ok(());
    }
    let mut handed_off = false;
    let mut offset = 0;
    let mut known_id = None;
    let id = hex_digest(&gif);
    let chunk_budget = gif.len().div_ceil(128 * 1024).max(gif.len().div_ceil(STICKER_SEND_CHUNK)) * 2 + 2;
    let send = async {
        // Long-link sends 128 KiB pieces across multi-record MMTLS packets,
        // matching upstream PR #1276 while validating acknowledgements strictly.
        for index in 0..chunk_budget {
            let chunk = StickerSendChunk {
                id: &id,
                recipient: &recipient,
                client_id: &client_id,
                source: &gif,
                offset,
                probe: index == 0,
            };
            let raw = link
                .send_sticker_chunk_with_quote_raw_guarded(
                    &chunk,
                    StickerChunkSize::LongLink,
                    quote.clone(),
                    || {
                        anyhow::ensure!(current(), "Foreground sticker scope ended");
                        handed_off = true;
                        Ok(())
                    },
                )
                .await?;
            let ack = StickerChunkSize::LongLink.decode_acknowledgement(&raw, &chunk)?;
            if let Some(server_id) = ack.server_id {
                anyhow::ensure!(
                    known_id.as_ref().is_none_or(|known| known == &server_id),
                    "Sticker receipt changed identity"
                );
                known_id = Some(server_id);
            }
            if ack.next_offset as usize == gif.len() {
                return known_id.ok_or_else(|| anyhow::anyhow!("Missing sticker receipt"));
            }
            offset = ack.next_offset;
        }
        anyhow::bail!("Exhausted sticker chunks")
    };
    let result = tokio::select! {
        biased;
        _ = reply.closed() => anyhow::bail!("Foreground sticker request ended"),
        result = send => result,
    };
    match result {
        Ok(server_id) => {
            let _ = reply.send(Some(TextOutcome::Accepted { server_id }));
            Ok(())
        }
        Err(error) => {
            let _ = reply.send(sticker_failure(handed_off, current()));
            // No later call may consume a response from this failed exchange.
            Err(error)
        }
    }
}

fn sticker_failure(handed_off: bool, current: bool) -> Option<TextOutcome> {
    if handed_off {
        Some(TextOutcome::NeedsReview)
    } else if !current {
        Some(TextOutcome::NotSubmitted)
    } else {
        None
    }
}

fn hex_digest(bytes: &[u8]) -> String {
    wechat_protocol::crypto::md5(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn heartbeat_interval(beat: wire::Heartbeat) -> Duration {
    Duration::from_secs(u64::from(beat.next_interval).clamp(30, 180))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{atomic::AtomicUsize, mpsc};
    use wechat_protocol::{
        transport::{
            AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, ProtocolTransport,
            StreamTransport, SystemClock, TransportFuture,
        },
        NativeOptions,
    };

    struct FakeStream {
        started: mpsc::Sender<()>,
        dropped: Arc<AtomicUsize>,
    }
    struct DropProbe(Arc<AtomicUsize>);
    impl Drop for DropProbe {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn push_specialized_hints_survive_passive_and_preserve_newest_sequence() {
        let feed = Feed::new(vec![], Arc::new(Wake::default()));
        for selector in [9, u32::MAX, 0] {
            feed.observe(Notification {
                command: wechat_protocol::push::OPENIM_CONTACT_NOTICE,
                selector,
            });
        }
        feed.observe(Notification {
            command: 24,
            selector: wechat_protocol::openim::OPENIM_SELECTOR,
        });
        feed.observe(Notification {
            command: wechat_protocol::push::FAVORITES_NOTIFY_COMMAND,
            selector: 9,
        });
        assert_eq!(feed.snapshot(None, true).unwrap().event_bits(), 0x80);
        let bits = feed.snapshot(None, false).unwrap().event_bits();
        assert_eq!(bits, 0x3c0 | (u64::from(u32::MAX) << 16));
        assert_eq!(feed.snapshot(None, false).unwrap().event_bits(), 0x80);
    }

    #[test]
    fn sticker_short_link_fallback_never_replays_a_handed_off_piece() {
        assert_eq!(sticker_failure(false, true), None);
        assert_eq!(
            sticker_failure(false, false),
            Some(TextOutcome::NotSubmitted)
        );
        assert_eq!(sticker_failure(true, true), Some(TextOutcome::NeedsReview));
        assert_eq!(sticker_failure(true, false), Some(TextOutcome::NeedsReview));
    }

    #[test]
    fn picture_in_picture_keeps_only_one_call_and_reissues_foreground_permission() {
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        let ordinary = gate.permit(generation).unwrap();
        let (heartbeat, heartbeat_stop, listening) = gate.heartbeat_scope(generation).unwrap();
        assert!(!listening);
        let call = gate.launch_call_permit(generation).unwrap();
        assert!(!gate.suspend_for_picture_in_picture(generation + 1, "current"));
        assert!(gate.suspend_for_picture_in_picture(generation, "current"));
        assert!(!gate.suspend_for_picture_in_picture(generation, "another"));
        assert!(gate.call_only());
        assert!(!ordinary.load(Ordering::Acquire));
        assert!(!heartbeat.load(Ordering::Acquire));
        assert!(heartbeat_stop.has_changed().unwrap_or(true));
        assert!(gate.heartbeat_scope(generation).is_none());
        assert!(call.load(Ordering::Acquire));
        assert!(gate.permit(generation).is_none());
        assert!(gate.launch_call_permit(generation).is_none());
        assert!(matches!(
            gate.snapshot(generation, Vec::new()),
            Err(PushError::Inactive)
        ));
        assert!(gate.may_observe_call(generation, "current"));
        assert!(!gate.may_observe_call(generation, "another"));
        assert!(!gate.may_observe_call(generation + 1, "current"));

        assert_eq!(gate.enable(), Some(generation));
        assert!(!gate.call_only() && !ordinary.load(Ordering::Acquire));
        let renewed = gate.permit(generation).unwrap();
        assert!(renewed.load(Ordering::Acquire));
        assert!(Arc::ptr_eq(
            &call,
            &gate.launch_call_permit(generation).unwrap()
        ));
        gate.disable();
        assert!(!renewed.load(Ordering::Acquire) && !call.load(Ordering::Acquire));
        assert!(!gate.may_observe_call(generation, "current"));
        assert_ne!(gate.enable(), Some(generation));
    }

    impl StreamTransport for FakeStream {
        fn connect<'a>(
            &'a self,
            _: &'a str,
            _: u16,
            _: Duration,
        ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
            let dropped = self.dropped.clone();
            let started = self.started.clone();
            Box::pin(async move {
                let _probe = DropProbe(dropped);
                started.send(()).unwrap();
                std::future::pending().await
            })
        }
    }
    impl HttpTransport for FakeStream {
        fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
            panic!("no short-link requests from the notification worker")
        }
    }

    struct RejectedPush;

    impl StreamTransport for RejectedPush {
        fn connect<'a>(
            &'a self,
            _: &'a str,
            _: u16,
            _: Duration,
        ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
            Box::pin(async {
                use wechat_protocol::{Service, ServiceRejected};
                Err(
                    ServiceRejected::new(Service::Heartbeat, ServiceRejected::SESSION_REJECTED)
                        .into(),
                )
            })
        }
    }

    impl HttpTransport for RejectedPush {
        fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
            panic!("the push worker must not submit a short-link request")
        }
    }

    #[test]
    fn foreground_push_rejection_keeps_guarded_short_sync_available() {
        let gate = Foreground::default();
        let id = gate.enable().unwrap();
        let transport = Arc::new(RejectedPush);
        let client = NativeClient::from_account_with_transport(
            crate::session_vault::tests::accepted(),
            NativeOptions::default(),
            ProtocolTransport::new(transport.clone(), transport, Arc::new(SystemClock::new())),
        )
        .unwrap();
        gate.start(id, vec![], client, Arc::new(AtomicBool::new(true)))
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        loop {
            let state = gate.snapshot(id, vec![]).unwrap().state;
            if state == PushState::Polling {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "push rejection was not reported"
            );
            thread::sleep(Duration::from_millis(5));
        }
        let (short_sync, _) = gate.sync_permit(id).unwrap();
        assert!(short_sync.load(Ordering::Acquire));
        gate.disable();
        assert!(!short_sync.load(Ordering::Acquire));
        assert!(matches!(
            gate.snapshot(id, vec![]),
            Err(PushError::Inactive)
        ));
        gate.await_stopped();
    }

    #[test]
    fn foreground_push_scope_guards_admission_and_cancels_live_transport() {
        let gate = Foreground::default();
        let owner = Arc::new(AtomicBool::new(true));
        let (started, calls) = mpsc::channel();
        let dropped = Arc::new(AtomicUsize::new(0));
        let fake = Arc::new(FakeStream {
            started,
            dropped: dropped.clone(),
        });
        let transport = ProtocolTransport::new(fake.clone(), fake, Arc::new(SystemClock::new()));
        let client = NativeClient::from_account_with_transport(
            crate::session_vault::tests::accepted(),
            NativeOptions::default(),
            transport,
        )
        .unwrap();
        assert_eq!(
            gate.start(1, vec![], client.clone(), owner.clone()),
            Err(PushError::Inactive)
        );
        let id = gate.enable().unwrap();
        assert_eq!(gate.enable(), Some(id));
        let permit = gate.permit(id).unwrap();
        assert_eq!(
            gate.start(id, vec![0xff], client.clone(), owner.clone()),
            Err(PushError::InvalidCursor)
        );
        assert!(calls.try_recv().is_err());

        gate.start(id, vec![], client.clone(), owner.clone())
            .unwrap();
        gate.start(id, vec![], client.clone(), owner.clone())
            .unwrap();
        calls.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(
            gate.snapshot(id, vec![]).unwrap().state,
            PushState::Starting
        );
        assert!(calls.try_recv().is_err());
        gate.disable();
        assert!(!permit.load(Ordering::Acquire));
        assert!(gate.permit(id).is_none());
        assert!(matches!(
            gate.snapshot(id, vec![]),
            Err(PushError::Inactive)
        ));
        gate.await_stopped();
        assert_eq!(dropped.load(Ordering::Acquire), 1);
        assert!(calls.try_recv().is_err());
        let next = gate.enable().unwrap();
        assert_ne!(next, id);
        assert_eq!(
            gate.start(id, vec![], client.clone(), owner.clone()),
            Err(PushError::Inactive)
        );
        assert_eq!(
            gate.start(next, vec![], client, Arc::new(AtomicBool::new(false))),
            Err(PushError::Inactive)
        );
        assert!(calls.try_recv().is_err());
    }

    #[test]
    fn foreground_push_passive_requires_a_live_worker_and_revokes_with_the_scope() {
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        assert!(!gate.enter_passive(generation));
        let (finish, hold) = mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let _ = hold.recv_timeout(Duration::from_secs(2));
        });
        {
            let mut inner = gate.0.lock().unwrap();
            let scope = inner.scope.as_ref().unwrap().clone();
            let feed = Arc::new(Feed::new(vec![], scope.wake));
            feed.listening();
            let (pages, _) = tokio::sync::mpsc::channel(1);
            let (stickers, _sticker_requests) = tokio::sync::mpsc::channel(1);
            let (typing, _typing_requests) = tokio::sync::mpsc::channel(1);
            inner.worker = Some(Worker {
                generation,
                allowed: scope.allowed,
                feed,
                pages,
                stickers,
                typing,
                thread,
            });
        }
        let old_call = gate.launch_call_permit(generation).unwrap();
        assert!(!gate.enter_passive(generation + 1));
        assert!(gate.enter_passive(generation));
        assert!(!old_call.load(Ordering::Acquire));
        let allowed = gate.passive_permit(generation).unwrap();
        assert!(gate.heartbeat_scope(generation).is_none());
        assert!(gate.sync_permit(generation).is_none());
        assert!(gate.launch_call_permit(generation).is_none());
        let passive = gate.take_events(generation).unwrap();
        assert!(
            !passive.messages_pending && !passive.contacts_pending && !passive.catch_up_pending
        );
        let original_feed = gate.0.lock().unwrap().worker.as_ref().unwrap().feed.clone();
        original_feed.hint();
        let live = gate.take_events(generation).unwrap();
        assert!(live.messages_pending && !live.contacts_pending && !live.catch_up_pending);
        assert!(!gate.resume_passive(generation + 1));
        assert!(gate.resume_passive(generation));
        assert!(!gate.resume_passive(generation));
        assert!(Arc::ptr_eq(
            &gate.sync_permit(generation).unwrap().0,
            &allowed
        ));
        assert!(!old_call.load(Ordering::Acquire));
        assert!(gate
            .launch_call_permit(generation)
            .unwrap()
            .load(Ordering::Acquire));
        assert!(Arc::ptr_eq(
            &gate.0.lock().unwrap().worker.as_ref().unwrap().feed,
            &original_feed
        ));
        let resumed = gate.take_events(generation).unwrap();
        assert!(!resumed.messages_pending && resumed.contacts_pending && resumed.catch_up_pending);
        assert!(gate.enter_passive(generation));
        {
            let inner = gate.0.lock().unwrap();
            inner
                .worker
                .as_ref()
                .unwrap()
                .feed
                .update(PushState::Polling);
        }
        assert!(!gate.resume_passive(generation));
        drop(finish);
        gate.disable();
        assert!(!allowed.load(Ordering::Acquire));
        assert!(gate.passive_permit(generation).is_none());
        gate.await_stopped();
    }

    #[test]
    fn foreground_reconnect_allows_one_fast_attempt_after_verified_drop() {
        let verified = Some(Duration::from_secs(1));
        let mut plan = ReconnectPlan::default();
        assert_eq!(plan.fast_delay(None, NetworkPath::Available, 0), None);
        assert_eq!(plan.fast_delay(verified, NetworkPath::Unknown, 0), None);
        assert_eq!(plan.fast_delay(verified, NetworkPath::Unavailable, 0), None);
        assert_eq!(plan.next_normal(0), Duration::from_secs(5));
        assert_eq!(plan.next_normal(0), Duration::from_secs(10));
        assert_eq!(
            plan.fast_delay(verified, NetworkPath::Available, 1_000),
            Some(Duration::from_secs(2))
        );
        assert_eq!(plan.fast_delay(None, NetworkPath::Available, 0), None);
        assert_eq!(
            plan.fast_delay(verified, NetworkPath::Available, 0),
            None,
            "a flapping connection cannot keep rearming"
        );
        for base in [5, 10, 20, 40] {
            assert_eq!(
                plan.next_normal(250),
                Duration::from_millis(base * 1_000 + 250)
            );
        }
        assert_eq!(plan.next_normal(0), Duration::from_millis(59_500));
        assert_eq!(plan.next_normal(500), Duration::from_secs(60));
        assert_eq!(
            plan.fast_delay(Some(Duration::from_secs(30)), NetworkPath::Available, 0),
            Some(Duration::from_secs(1))
        );
        assert_eq!(plan.next_normal(0), Duration::from_secs(5));
    }

    #[test]
    fn foreground_fast_retry_abandons_the_fast_timer_when_path_becomes_unavailable() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap();
        runtime.block_on(async {
            let (path, mut network) = watch::channel(NetworkPath::Available);
            assert!(wait_fast_reconnect(&mut network, Duration::ZERO).await);
            path.send_replace(NetworkPath::Unknown);
            assert!(!wait_fast_reconnect(&mut network, Duration::ZERO).await);
            path.send_replace(NetworkPath::Available);
            let (ready, ()) = tokio::join!(
                wait_fast_reconnect(&mut network, Duration::from_secs(2)),
                async {
                    tokio::task::yield_now().await;
                    path.send_replace(NetworkPath::Unavailable);
                },
            );
            assert!(!ready);
        });
    }

    #[test]
    fn foreground_network_path_is_scoped_to_the_current_generation() {
        let gate = Foreground::default();
        let first = gate.enable().unwrap();
        assert!(gate.set_network_path(first, NetworkPath::Available));
        assert!(!gate.set_network_path(first + 1, NetworkPath::Unavailable));
        assert_eq!(
            *gate
                .0
                .lock()
                .unwrap()
                .scope
                .as_ref()
                .unwrap()
                .network
                .borrow(),
            NetworkPath::Available
        );
        gate.disable();
        assert!(!gate.set_network_path(first, NetworkPath::Unavailable));
        let next = gate.enable().unwrap();
        assert!(!gate.set_network_path(first, NetworkPath::Available));
        assert_eq!(
            *gate
                .0
                .lock()
                .unwrap()
                .scope
                .as_ref()
                .unwrap()
                .network
                .borrow(),
            NetworkPath::Unknown
        );
        assert!(gate.set_network_path(next, NetworkPath::Unavailable));
        assert!(NetworkPath::from_ffi(3).is_none());
    }

    #[test]
    fn foreground_fallback_heartbeat_uses_only_message_hint_bits_and_bounded_interval() {
        for (selector, pending) in [
            (0, false),
            (8, false),
            (16, false),
            (1, true),
            (2, true),
            (4, true),
            (12, true),
        ] {
            let reply = FallbackHeartbeat::from(wire::Heartbeat {
                selector,
                next_interval: 12,
            });
            assert_eq!(reply.messages_pending, pending);
            assert_eq!(reply.next_seconds, 12);
        }
        let special = FallbackHeartbeat::from(wire::Heartbeat {
            selector: wechat_protocol::openim::OPENIM_SELECTOR
                | wechat_protocol::moments::SYNC_SELECTOR,
            next_interval: 5,
        });
        assert!(
            special.open_im_sync_pending && special.moments_pending && !special.messages_pending
        );
        let short = FallbackHeartbeat::from(wire::Heartbeat {
            selector: 0,
            next_interval: 0,
        });
        let long = FallbackHeartbeat::from(wire::Heartbeat {
            selector: 0,
            next_interval: u32::MAX,
        });
        assert_eq!((short.next_seconds, long.next_seconds), (5, 30));
        assert_eq!(
            serde_json::to_value(short).unwrap(),
            serde_json::json!({"messagesPending": false, "momentsPending": false, "openIMSyncPending": false, "nextSeconds": 5})
        );
    }

    #[test]
    fn foreground_push_wakes_once_per_coalesced_hint_and_revokes_old_context() {
        unsafe extern "C" fn count(context: *mut c_void) {
            unsafe { &*context.cast::<AtomicUsize>() }.fetch_add(1, Ordering::Relaxed);
        }
        let first = AtomicUsize::new(0);
        let second = AtomicUsize::new(0);
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        let first_ptr = &first as *const AtomicUsize as usize;
        let second_ptr = &second as *const AtomicUsize as usize;
        assert!(!gate.set_wake(generation + 1, Some(count), first_ptr));
        assert!(gate.set_wake(generation, Some(count), first_ptr));
        assert!(!gate.set_wake(generation, Some(count), second_ptr));
        let wake = || gate.0.lock().unwrap().scope.as_ref().unwrap().wake.clone();
        let feed = Feed::new(vec![], wake());
        feed.listening();
        feed.hint();
        feed.update(PushState::Listening);
        assert_eq!(first.load(Ordering::Relaxed), 2);
        feed.set_cursor(vec![9, 5]).unwrap();
        assert_eq!(feed.cursor().unwrap(), vec![9, 5]);
        let snapshot = feed.snapshot(None, false).unwrap();
        assert_eq!(snapshot.event_bits(), 0x9d);
        assert_eq!(
            feed.cursor().unwrap(),
            vec![9, 5],
            "taking events does not replace the committed cursor"
        );
        feed.hint();
        feed.hint();
        assert_eq!(first.load(Ordering::Relaxed), 3);

        assert!(gate.suspend_for_picture_in_picture(generation, "call_fixture"));
        feed.update(PushState::Reconnecting);
        assert_eq!(first.load(Ordering::Relaxed), 3);

        feed.observe(Notification {
            command: 24,
            selector: 0x100,
        });
        let moments_snapshot = feed.snapshot(None, false).unwrap();
        assert!(moments_snapshot.moments_pending);
        assert_eq!(moments_snapshot.event_bits() & MOMENTS_EVENT, MOMENTS_EVENT);

        assert_eq!(gate.enable(), Some(generation));
        assert!(gate.set_wake(generation, Some(count), second_ptr));
        // The cancelled Swift task may unregister after PiP returned:
        // its old context must not remove the new subscription.
        assert!(gate.set_wake(generation, None, first_ptr));
        let replacement = Feed::new(vec![], wake());
        feed.update(PushState::Polling);
        assert_eq!(second.load(Ordering::Relaxed), 0);
        replacement.listening();
        assert_eq!(second.load(Ordering::Relaxed), 1);
        assert!(gate.set_wake(generation, None, second_ptr));
        replacement.update(PushState::Reconnecting);
        gate.disable();
        assert_eq!(second.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn contact_page_keeps_the_trigger_across_pages_and_defers_new_notices() {
        let feed = Feed::new(vec![], Arc::new(Wake::default()));
        let page = |more| {
            let (scene, n) = feed.contacts.lock().unwrap().begin(more);
            (scene.wire(), n)
        };
        assert_eq!(page(false), (7, 0));
        let push = |selector| {
            feed.observe(Notification {
                command: 356,
                selector,
            })
        };
        push(17);
        assert_eq!(page(false), (3, 17));
        push(21);
        push(0);
        assert_eq!(page(true), (4, 17));
        assert_eq!(page(false), (3, 21));
        feed.contacts.lock().unwrap().retry();
        assert_eq!(page(false), (3, 21));
        push(0);
        assert_eq!(page(false), (3, 0));
    }

    #[test]
    fn foreground_push_hints_coalesce_and_non_message_notices_do_not_trigger_sync() {
        let feed = Feed::new(vec![], Arc::new(Wake::default()));
        feed.observe(Notification {
            command: 356,
            selector: 0x20004,
        });
        feed.observe(Notification {
            command: 24,
            selector: 16,
        });
        let contact_hint = feed.snapshot(None, false).unwrap();
        assert!(!contact_hint.messages_pending && contact_hint.contacts_pending);
        feed.observe(Notification {
            command: 24,
            selector: 3,
        });
        feed.observe(Notification {
            command: 24,
            selector: 5,
        });
        let durable_cursor = vec![1, 4]; // Feed stores bytes; callers validate the real cursor.
        let record = feed.snapshot(Some(durable_cursor.clone()), false).unwrap();
        assert_eq!(
            serde_json::to_value(record).unwrap(),
            serde_json::json!({
                "state":"starting", "messages_pending":true, "contacts_pending":false, "catch_up_pending":false, "moments_pending":false,
                "favorites_pending":false,"openim_sync_pending":false,"openim_contact_sequence":null,"typing_pushes_pending":false,
                "clawbot_sync_pending":false,"clawbot_contact_pending":false
            })
        );
        assert_eq!(feed.cursor().unwrap(), durable_cursor);
        assert!(!feed.snapshot(None, false).unwrap().messages_pending);
        assert_eq!(
            heartbeat_interval(wire::Heartbeat {
                next_interval: 0,
                selector: 0
            }),
            Duration::from_secs(30)
        );
        assert_eq!(
            heartbeat_interval(wire::Heartbeat {
                next_interval: 500,
                selector: 0
            }),
            Duration::from_secs(180)
        );
    }

    #[test]
    fn passive_reconnect_flag_resets_when_returning_to_foreground() {
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        let wake = gate.0.lock().unwrap().scope.as_ref().unwrap().wake.clone();
        let feed = Arc::new(Feed::new(vec![], wake));
        feed.listening();
        let allowed = gate
            .0
            .lock()
            .unwrap()
            .scope
            .as_ref()
            .unwrap()
            .allowed
            .clone();
        let (_tx1, _rx1) = tokio::sync::mpsc::channel::<PageRequest>(1);
        let (_tx2, _rx2) = tokio::sync::mpsc::channel::<StickerRequest>(1);
        let (_tx3, _rx3) = tokio::sync::mpsc::channel::<TypingRequest>(1);
        gate.0.lock().unwrap().worker = Some(Worker {
            generation,
            allowed,
            feed,
            pages: _tx1,
            stickers: _tx2,
            typing: _tx3,
            thread: thread::spawn(|| thread::sleep(Duration::from_millis(80))),
        });
        assert!(gate.enter_passive_with_reconnect(generation, true));
        assert!(gate
            .0
            .lock()
            .unwrap()
            .scope
            .as_ref()
            .unwrap()
            .passive_reconnect
            .load(Ordering::Acquire));
        assert!(gate.resume_passive(generation));
        assert!(!gate
            .0
            .lock()
            .unwrap()
            .scope
            .as_ref()
            .unwrap()
            .passive_reconnect
            .load(Ordering::Acquire));
        gate.disable();
        gate.await_stopped();
    }

    #[test]
    fn typing_pushes_set_event_bit_bound_queue_and_drain() {
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        let feed = {
            let mut inner = gate.0.lock().unwrap();
            let scope = inner.scope.as_ref().unwrap().clone();
            let feed = Arc::new(Feed::new(vec![], scope.wake));
            feed.listening();
            let (pages, _) = tokio::sync::mpsc::channel(1);
            let (stickers, _) = tokio::sync::mpsc::channel(1);
            let (typing, _) = tokio::sync::mpsc::channel(1);
            inner.worker = Some(Worker {
                generation,
                allowed: scope.allowed,
                feed: feed.clone(),
                pages,
                stickers,
                typing,
                thread: thread::spawn(|| {}),
            });
            feed
        };
        let mut pushes = Vec::new();
        for i in 0..35 {
            pushes.push(wechat_protocol::typing::TypingStatusPush {
                seq: i,
                status: wechat_protocol::typing::TypingStatus::Typing,
                sender: format!("wxid_{i}"),
            });
        }
        pushes.push(wechat_protocol::typing::TypingStatusPush {
            seq: 99,
            status: wechat_protocol::typing::TypingStatus::Typing,
            sender: "bad\nsender".into(),
        });
        feed.record_typing_pushes(pushes);
        let bits = gate.take_events(generation).unwrap().event_bits();
        assert_ne!(bits & TYPING_PUSH_EVENT, 0);
        let drained = gate.take_typing_pushes(generation);
        assert_eq!(drained.len(), 32);
        assert_eq!(drained[0].sender, "wxid_3");
        assert_eq!(drained[31].sender, "wxid_34");
        assert!(gate.take_typing_pushes(generation).is_empty());
        gate.disable();
        gate.await_stopped();
    }

    #[test]
    fn clawbot_notices_set_distinct_event_bits_without_clobbering_openim_sequence() {
        let wake = Arc::new(Wake::default());
        let feed = Feed::new(vec![], wake);
        feed.observe(Notification {
            command: wechat_protocol::push::OPENIM_CONTACT_NOTICE,
            selector: 0x1234_5678,
        });
        feed.observe(Notification {
            command: wechat_protocol::push::CLAWBOT_NOTICE,
            selector: 24,
        });
        feed.observe(Notification {
            command: wechat_protocol::push::CLAWBOT_CONTACT_NOTICE,
            selector: 0,
        });
        let snap = feed.snapshot(None, false).unwrap();
        assert!(snap.clawbot_sync_pending);
        assert!(snap.clawbot_contact_pending);
        assert_eq!(snap.openim_contact_sequence, Some(0x1234_5678));
        let bits = snap.event_bits();
        assert_ne!(bits & CLAWBOT_SYNC_EVENT, 0);
        assert_ne!(bits & CLAWBOT_CONTACT_EVENT, 0);
        assert_ne!(bits & OPENIM_CONTACT_EVENT, 0);
        assert_eq!((bits >> 16) as u32, 0x1234_5678);
    }
}
