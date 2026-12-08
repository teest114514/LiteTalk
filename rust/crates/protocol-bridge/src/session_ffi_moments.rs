use super::*;

/// One-shot media capability. Source admission runs on the account queue;
/// the owned job downloads without holding the session lock or a session pointer.
pub struct XMMomentsMediaJob {
    job: crate::moments_media::Job,
    allowed: Arc<AtomicBool>,
    scope: Arc<AtomicBool>,
    used: AtomicBool,
}

impl XMNativeSession {
    fn prepare_moments_media_job(
        &self,
        input: crate::moments_media::Input,
    ) -> Result<XMMomentsMediaJob, Value> {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return Err(problem("cancelled"));
        }
        let Some(scope) = self.foreground.permit(input.generation) else {
            return Err(problem("cancelled"));
        };
        let Ok(scene) = self.scene.lock() else {
            return Err(problem("cancelled"));
        };
        if scene.paused || self.foreground.call_only() || self.foreground.is_passive() {
            return Err(problem("cancelled"));
        }
        let Ok(state) = self.state.try_lock() else {
            return Err(problem("busy"));
        };
        let SessionState::Active(session) = &*state else {
            return Err(problem("invalid_state"));
        };
        let job = session
            .prepare_moments_media(&input)
            .map_err(session_problem)?;
        Ok(XMMomentsMediaJob {
            job,
            allowed: self.allowed.clone(),
            scope,
            used: AtomicBool::new(false),
        })
    }
}

impl XMMomentsMediaJob {
    fn run(&self, file: std::fs::File, transfer: &XMFileTransfer) -> Value {
        if self.used.swap(true, Ordering::AcqRel) {
            return problem("invalid_state");
        }
        let current = || {
            self.allowed.load(Ordering::Acquire)
                && self.scope.load(Ordering::Acquire)
                && self.job.current()
                && transfer.0.load(Ordering::Acquire)
        };
        if !current() || tokio::runtime::Handle::try_current().is_ok() {
            return problem("cancelled");
        }
        let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        else {
            return problem("transport_unavailable");
        };
        let Ok(mut sink) = crate::attachment_sink::AttachmentSink::new(
            file,
            crate::moments_media::MAX_BYTES as u64,
        ) else {
            return problem("invalid_request");
        };
        let outcome:Result<Value,crate::moments_media::Failure>=runtime.block_on(async {
            let (bytes,kind)=self.job.run(self.allowed.clone(),self.scope.clone(),transfer.0.clone()).await?;
            let receipt=crate::channels_playback::stage_verified(&bytes,&mut sink,current).await;
            if !current(){sink.discard().await;return Err(SessionError::Terminal.into());}
            let (length,sha)=receipt.map_err(|_|crate::moments_media::Failure::from(SessionError::MediaStorage))?;
            Ok(json!({"kind":"verifiedFile","verifiedFile":{"byteCount":length,"sha256":sha},"momentsMediaKind":kind}))
        });
        match outcome {
            Ok(value) => value,
            Err(error) => json!({"kind":"error","error":error.code,"momentsMediaError":error}),
        }
    }
}

/// Freeze a same-account media slot; performs no media network I/O.
/// # Safety
/// Pointers must stay readable, and failure must be writable for one reply.
/// Free a nonnull returned job once; free the failure reply once on refusal.
#[no_mangle]
pub unsafe extern "C" fn xm_session_prepare_moments_media(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    failure: *mut XMNativeReply,
) -> *mut XMMomentsMediaJob {
    let Some(failure) = (unsafe { failure.as_mut() }) else {
        return std::ptr::null_mut();
    };
    *failure = XMNativeReply {
        bytes: std::ptr::null_mut(),
        len: 0,
    };
    let prepared = (|| {
        let handle = (unsafe { handle.as_ref() }).ok_or_else(|| problem("invalid_handle"))?;
        let input = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
            .and_then(|v| serde_json::from_slice::<crate::moments_media::Input>(v).ok())
            .ok_or_else(|| problem("invalid_request"))?;
        handle.prepare_moments_media_job(input)
    })();
    match prepared {
        Ok(job) => Box::into_raw(Box::new(job)),
        Err(error) => {
            *failure = envelope(error);
            std::ptr::null_mut()
        }
    }
}

/// Consume a prepared slot into an empty, exclusively owned private file.
/// # Safety
/// The job and transfer must remain live and the descriptor exclusive. A job
/// permits one invocation only. Free the reply and later the job exactly once.
#[no_mangle]
pub unsafe extern "C" fn xm_moments_media_job_into(
    job: *const XMMomentsMediaJob,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(job) = (unsafe { job.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0 || !transfer.0.load(Ordering::Acquire) {
        return envelope(problem("cancelled"));
    }
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    envelope(crate::native_transport::with_media_downlink(
        &transfer.1,
        || job.run(owned.into(), transfer),
    ))
}

/// Release an unused or completed media capability.
/// # Safety
/// Pass only a live pointer returned by prepare, once, after all uses finish.
#[no_mangle]
pub unsafe extern "C" fn xm_moments_media_job_free(job: *mut XMMomentsMediaJob) {
    if !job.is_null() {
        drop(unsafe { Box::from_raw(job) });
    }
}

/// Legacy synchronous wrapper; new callers prepare on the account queue first.
/// # Safety
/// All pointers must be live and the output descriptor exclusive. Free reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_moments_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let mut failure = XMNativeReply {
        bytes: std::ptr::null_mut(),
        len: 0,
    };
    let job = unsafe { xm_session_prepare_moments_media(handle, control, len, &mut failure) };
    if job.is_null() {
        return failure;
    }
    let reply = unsafe { xm_moments_media_job_into(job, fd, transfer) };
    unsafe { xm_moments_media_job_free(job) };
    reply
}

const MAX_PUBLISH_MEDIA_ITEMS: usize = 9;
const MAX_PUBLISH_MEDIA_BLOB_BYTES: usize = 16 * 1024 * 1024;
const MAX_PUBLISH_TOTAL_MEDIA_BYTES: usize = 64 * 1024 * 1024;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct PublishEnvelope {
    generation: u64,
    intent: crate::moments::PublishIntent,
}

impl XMNativeSession {
    fn publish_moment(
        &self,
        envelope: PublishEnvelope,
        media_blobs: &[&[u8]],
        transfer: Option<&XMFileTransfer>,
    ) -> Value {
        let not_submitted = |reason: &str| {
            json!({
                "kind": "moments_publish_outcome",
                "account": envelope.intent.account,
                "momentsPublishOutcome": {
                    "operation": envelope.intent.operation,
                    "status": "not_submitted",
                    "reason": reason,
                }
            })
        };
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return not_submitted("scope_ended");
        }
        if transfer.is_some_and(|t| !t.0.load(Ordering::Acquire)) {
            return not_submitted("cancelled");
        }
        let Some(scope) = self.foreground.permit(envelope.generation) else {
            return not_submitted("scope_ended");
        };
        let _scene_guard;
        let scene_scope = {
            let Ok(mut scene) = self.scene.lock() else {
                return not_submitted("scope_ended");
            };
            if scene.paused || self.foreground.call_only() || self.foreground.is_passive() {
                return not_submitted("scope_ended");
            }
            let permit = Arc::new(AtomicBool::new(true));
            scene.read = Some(permit.clone());
            _scene_guard = SceneRead(&self.scene, permit.clone());
            permit
        };
        let Some(mut state) = self.lock_operation() else {
            return not_submitted("busy");
        };
        let SessionState::Active(session) = &mut *state else {
            return not_submitted("invalid_state");
        };
        self.runtime.block_on(session.moments_publish(
            envelope.intent,
            media_blobs,
            self.allowed.clone(),
            scope,
            scene_scope,
            transfer.map(|t| t.0.clone()),
        ))
    }
}

/// Publish one Moments post with optional prepared binary media payloads
/// (0 items for plain text, 1..=9 JPEGs for images, or [mp4, poster_jpeg] for video).
/// # Safety
/// All non-null pointers must remain readable for the duration of the call.
/// Free the returned reply exactly once with `xm_session_reply_free`.
#[no_mangle]
pub unsafe extern "C" fn xm_session_publish_moment(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    media_ptrs: *const *const u8,
    media_lens: *const usize,
    media_count: usize,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(raw) = (unsafe { checked_bytes(control, len, MAX_REQUEST) }) else {
        return envelope(problem("invalid_request"));
    };
    let Ok(parsed) = serde_json::from_slice::<PublishEnvelope>(raw) else {
        return envelope(problem("invalid_request"));
    };
    if media_count > MAX_PUBLISH_MEDIA_ITEMS {
        return envelope(problem("invalid_request"));
    }
    let mut blobs: Vec<&[u8]> = Vec::with_capacity(media_count);
    let mut total_bytes = 0usize;
    if media_count > 0 {
        if media_ptrs.is_null() || media_lens.is_null() {
            return envelope(problem("invalid_request"));
        }
        let ptrs = unsafe { std::slice::from_raw_parts(media_ptrs, media_count) };
        let lens = unsafe { std::slice::from_raw_parts(media_lens, media_count) };
        for (&ptr, &item_len) in ptrs.iter().zip(lens.iter()) {
            let Some(slice) =
                (unsafe { checked_bytes(ptr, item_len, MAX_PUBLISH_MEDIA_BLOB_BYTES) })
            else {
                return envelope(problem("invalid_request"));
            };
            let Some(next_total) = total_bytes.checked_add(slice.len()) else {
                return envelope(problem("invalid_request"));
            };
            if next_total > MAX_PUBLISH_TOTAL_MEDIA_BYTES {
                return envelope(problem("invalid_request"));
            }
            total_bytes = next_total;
            blobs.push(slice);
        }
    }
    let transfer_ref = unsafe { transfer.as_ref() };
    envelope(handle.publish_moment(parsed, &blobs, transfer_ref))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn moments_prepare_invalid_handle_returns_owned_refusal_not_a_capability() {
        let mut failure = XMNativeReply {
            bytes: std::ptr::null_mut(),
            len: 0,
        };
        let job = unsafe {
            xm_session_prepare_moments_media(std::ptr::null(), std::ptr::null(), 0, &mut failure)
        };
        assert!(job.is_null());
        assert!(failure.len > 0 && failure.len < 4096);
        let bytes = unsafe { std::slice::from_raw_parts(failure.bytes, failure.len) };
        let value: Value = serde_json::from_slice(bytes).unwrap();
        assert_eq!(value["error"], "invalid_handle");
        unsafe { super::super::xm_session_reply_free(failure) };
        assert!(unsafe {
            xm_session_prepare_moments_media(
                std::ptr::null(),
                std::ptr::null(),
                0,
                std::ptr::null_mut(),
            )
        }
        .is_null());
        unsafe { xm_moments_media_job_free(std::ptr::null_mut()) };
    }
}
