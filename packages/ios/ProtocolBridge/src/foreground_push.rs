//! One foreground-only notification worker per account handle. Push events
//! are hints, not inbox records. Cursor ownership stays with the app's
//! transactional sync, and the worker cannot submit a chat mutation.
use serde::Serialize;
use std::{
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::Duration,
};
use tokio::{sync::{mpsc, oneshot, watch}, time::Instant};
use wechat_protocol::{is_session_rejected, push::Notification, wire, NativeClient};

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

#[derive(Serialize)]
pub(crate) struct Snapshot {
    state: PushState,
    messages_pending: bool,
    contacts_pending: bool,
}

struct Feed {
    cursor: Mutex<Vec<u8>>,
    kind: AtomicU8,
    pending: AtomicBool,
    contacts_pending: AtomicBool,
}

impl Feed {
    fn new(cursor: Vec<u8>) -> Self {
        Self {
            cursor: Mutex::new(cursor),
            kind: AtomicU8::new(PushState::Starting as u8),
            pending: AtomicBool::new(false),
            contacts_pending: AtomicBool::new(false),
        }
    }

    fn update(&self, state: PushState) {
        self.kind.store(state as u8, Ordering::Release);
    }

    fn snapshot(&self, cursor: Vec<u8>) -> Result<Snapshot, PushError> {
        *self.cursor.lock().map_err(|_| PushError::Unavailable)? = cursor;
        let state = match self.kind.load(Ordering::Acquire) {
            kind if kind == PushState::Listening as u8 => PushState::Listening,
            kind if kind == PushState::Reconnecting as u8 => PushState::Reconnecting,
            kind if kind == PushState::Polling as u8 => PushState::Polling,
            _ => PushState::Starting,
        };
        Ok(Snapshot {
            state,
            messages_pending: self.pending.swap(false, Ordering::AcqRel),
            contacts_pending: self.contacts_pending.swap(false, Ordering::AcqRel),
        })
    }

    fn hint(&self) {
        self.pending.store(true, Ordering::Release);
    }

    fn observe(&self, notice: Notification) {
        if notice.command == 24 && notice.selector & 7 != 0 {
            self.hint();
        } else if notice.command == 356
            && u64::from(notice.selector) & wechat_protocol::contact_sync::CONTACT_SELECTOR != 0
        {
            self.contacts_pending.store(true, Ordering::Release);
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

#[derive(Clone)]
struct Scope {
    generation: u64,
    allowed: Arc<AtomicBool>,
    call_allowed: Arc<AtomicBool>,
    stop: watch::Sender<bool>,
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
    }
}

struct Worker {
    generation: u64,
    allowed: Arc<AtomicBool>,
    feed: Arc<Feed>,
    pages: mpsc::Sender<PageRequest>,
    thread: JoinHandle<()>,
}

struct PageRequest {
    cursor: Vec<u8>,
    reply: oneshot::Sender<wire::SyncBatch>,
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
                scope.stop = watch::channel(false).0;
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
            call_allowed: Arc::new(AtomicBool::new(true)),
            stop,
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
        let Ok(mut gate) = self.0.lock() else { return false; };
        if let Some(current) = gate.picture_in_picture.as_deref() {
            return current == id && gate.scope.as_ref().is_some_and(|s| s.generation == generation);
        }
        let Some(scope) = gate.scope.as_ref().filter(|scope| scope.generation == generation) else {
            return false;
        };
        scope.suspend_feed();
        gate.picture_in_picture = Some(id.into());
        true
    }

    pub(crate) fn call_only(&self) -> bool {
        self.0.lock().map_or(true, |gate| gate.picture_in_picture.is_some())
    }

    pub(crate) fn launch_call_permit(&self, generation: u64) -> Option<Arc<AtomicBool>> {
        let gate = self.0.lock().ok()?;
        let scope = gate.scope.as_ref().filter(|scope| scope.generation == generation)?;
        (gate.picture_in_picture.is_none() && scope.allowed.load(Ordering::Acquire))
            .then(|| scope.call_allowed.clone())
    }

    pub(crate) fn may_observe_call(&self, generation: u64, id: &str) -> bool {
        self.0.lock().is_ok_and(|gate| {
            gate.scope.as_ref().is_some_and(|scope| {
                scope.generation == generation && scope.call_allowed.load(Ordering::Acquire)
                    && gate.picture_in_picture.as_deref().is_none_or(|current| current == id)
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

    pub(crate) fn sync_permit(&self, generation: u64) -> Option<(Arc<AtomicBool>, Option<u64>)> {
        let gate = self.0.lock().ok()?;
        let scope = gate.scope.as_ref().filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))?;
        Some((scope.allowed.clone(), scope.started_at))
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
            .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire) && owner_allowed.load(Ordering::Acquire))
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
        let feed = Arc::new(Feed::new(cursor));
        let target = feed.clone();
        let (pages, mut requests) = mpsc::channel(1);
        let mut stopped = scope.stop.subscribe();
        let permission = scope.allowed.clone();
        let thread = thread::Builder::new()
            .name("xiaomei-foreground-push".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    target.update(PushState::Reconnecting);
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
                        () = run(&client, &target, current, &mut requests) => {}
                    }
                });
            })
            .map_err(|_| PushError::Unavailable)?;
        gate.worker = Some(Worker {
            generation,
            allowed: permission,
            feed,
            pages,
            thread,
        });
        Ok(())
    }

    /// Request one page on the already-associated socket. The caller retains
    /// ownership of the cursor and can fall back to the authenticated short link.
    pub(crate) async fn sync_page(&self, generation: u64, cursor: &[u8]) -> Option<wire::SyncBatch> {
        if !valid_cursor(cursor) { return None; }
        let (reply, result) = oneshot::channel();
        {
            let gate = self.0.lock().ok()?;
            let scope = gate.scope.as_ref().filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))?;
            let worker = gate.worker.as_ref().filter(|w| w.generation == generation
                && Arc::ptr_eq(&w.allowed, &scope.allowed)
                && w.feed.kind.load(Ordering::Acquire) == PushState::Listening as u8)?;
            worker.pages.try_send(PageRequest { cursor: cursor.to_vec(), reply }).ok()?;
        }
        tokio::time::timeout(Duration::from_secs(15), result).await.ok()?.ok()
    }

    pub(crate) fn snapshot(&self, generation: u64, cursor: Vec<u8>) -> Result<Snapshot, PushError> {
        if !valid_cursor(&cursor) {
            return Err(PushError::InvalidCursor);
        }
        let gate = self.0.lock().map_err(|_| PushError::Unavailable)?;
        let scope = gate.scope.as_ref()
            .filter(|s| s.generation == generation && s.allowed.load(Ordering::Acquire))
            .ok_or(PushError::Inactive)?;
        let worker = gate
            .worker
            .as_ref()
            .filter(|w| w.generation == generation && Arc::ptr_eq(&w.allowed, &scope.allowed))
            .ok_or(PushError::Inactive)?;
        let mut result = worker.feed.snapshot(cursor)?;
        if worker.thread.is_finished() {
            result.state = PushState::Polling;
        }
        Ok(result)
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

async fn run(client: &NativeClient, feed: &Feed, current: impl Fn() -> bool,
             requests: &mut mpsc::Receiver<PageRequest>) {
    let mut delay = Duration::from_secs(5);
    let permit = || {
        anyhow::ensure!(current(), "Foreground notification scope ended");
        Ok(())
    };
    while current() {
        let mut connected_at = None;
        let result = async {
            permit()?;
            let mut link = client.open_push_connection().await?;
            permit()?;
            let beat = link.heartbeat_guarded(&feed.cursor()?, permit).await?;
            permit()?;
            connected_at = Some(Instant::now());
            feed.update(PushState::Listening);
            // Catch up once on every new socket, including after a gap.
            feed.hint();
            feed.contacts_pending.store(true, Ordering::Release);
            let mut next = Instant::now() + heartbeat_interval(beat);
            let mut scene = 6;
            loop {
                permit()?;
                if let Ok(PageRequest { cursor, mut reply }) = requests.try_recv() {
                    if reply.is_closed() { continue; }
                    // A timed-out in-flight request invalidates this socket:
                    // never let a later RPC consume its late response.
                    let page = tokio::select! {
                        biased;
                        _ = reply.closed() => anyhow::bail!("Foreground page request ended"),
                        result = link.sync_guarded(&cursor, scene, permit) => result?,
                    };
                    permit()?;
                    if !page.continuation { scene = 6; }
                    let _ = reply.send(page);
                    continue;
                }
                let remaining = next.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    let beat = link.heartbeat_guarded(&feed.cursor()?, permit).await?;
                    permit()?;
                    if beat.selector & 7 != 0 {
                        if scene == 6 { scene = 7; }
                        feed.hint();
                    }
                    next = Instant::now() + heartbeat_interval(beat);
                } else if let Some(hint) = link.poll(remaining.min(Duration::from_secs(1))).await? {
                    permit()?;
                    if hint.command == 24 && hint.selector & 7 != 0 { scene = 1; }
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
        if result.as_ref().is_err_and(is_session_rejected) {
            // A long-link rejection ends this worker, not the foreground
            // generation. The account's guarded short-link sync can still
            // reconcile messages and verify whether authorization is valid.
            feed.update(PushState::Polling);
            return;
        }
        feed.update(PushState::Reconnecting);
        if connected_at.is_some_and(|since| since.elapsed() >= Duration::from_secs(30)) {
            delay = Duration::from_secs(5);
        }
        tokio::time::sleep(delay).await;
        delay = (delay * 2).min(Duration::from_secs(60));
    }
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
    fn picture_in_picture_keeps_only_one_call_and_reissues_foreground_permission() {
        let gate = Foreground::default();
        let generation = gate.enable().unwrap();
        let ordinary = gate.permit(generation).unwrap();
        let call = gate.launch_call_permit(generation).unwrap();
        assert!(!gate.suspend_for_picture_in_picture(generation + 1, "current"));
        assert!(gate.suspend_for_picture_in_picture(generation, "current"));
        assert!(!gate.suspend_for_picture_in_picture(generation, "another"));
        assert!(gate.call_only());
        assert!(!ordinary.load(Ordering::Acquire));
        assert!(call.load(Ordering::Acquire));
        assert!(gate.permit(generation).is_none());
        assert!(gate.launch_call_permit(generation).is_none());
        assert!(matches!(gate.snapshot(generation, Vec::new()), Err(PushError::Inactive)));
        assert!(gate.may_observe_call(generation, "current"));
        assert!(!gate.may_observe_call(generation, "another"));
        assert!(!gate.may_observe_call(generation + 1, "current"));

        assert_eq!(gate.enable(), Some(generation));
        assert!(!gate.call_only() && !ordinary.load(Ordering::Acquire));
        let renewed = gate.permit(generation).unwrap();
        assert!(renewed.load(Ordering::Acquire));
        assert!(Arc::ptr_eq(&call, &gate.launch_call_permit(generation).unwrap()));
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
        fn connect<'a>(&'a self, _: &'a str, _: u16, _: Duration)
            -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>>
        {
            Box::pin(async {
                use wechat_protocol::{Service, ServiceRejected};
                Err(ServiceRejected::new(Service::Heartbeat, ServiceRejected::SESSION_REJECTED).into())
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
        ).unwrap();
        gate.start(id, vec![], client, Arc::new(AtomicBool::new(true))).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        loop {
            let state = gate.snapshot(id, vec![]).unwrap().state;
            if state == PushState::Polling { break; }
            assert!(std::time::Instant::now() < deadline, "push rejection was not reported");
            thread::sleep(Duration::from_millis(5));
        }
        let (short_sync, _) = gate.sync_permit(id).unwrap();
        assert!(short_sync.load(Ordering::Acquire));
        gate.disable();
        assert!(!short_sync.load(Ordering::Acquire));
        assert!(matches!(gate.snapshot(id, vec![]), Err(PushError::Inactive)));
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
    fn foreground_push_hints_coalesce_and_non_message_notices_do_not_trigger_sync() {
        let feed = Feed::new(vec![]);
        feed.observe(Notification {
            command: 356,
            selector: 0x20004,
        });
        feed.observe(Notification {
            command: 24,
            selector: 16,
        });
        let contact_hint = feed.snapshot(vec![]).unwrap();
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
        let record = feed.snapshot(durable_cursor.clone()).unwrap();
        assert_eq!(
            serde_json::to_value(record).unwrap(),
            serde_json::json!({
                "state":"starting", "messages_pending":true, "contacts_pending":false
            })
        );
        assert_eq!(feed.cursor().unwrap(), durable_cursor);
        assert!(!feed.snapshot(vec![]).unwrap().messages_pending);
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
}
