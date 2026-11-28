//! Explicit iOS voice/video rejection through the shared direct callee engine.
//! No caller-provided wire bytes, endpoint, task IDs, or account secrets.

use crate::call_notifications::DeclineOffer;
use anyhow::{ensure, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    cell::Cell,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Instant,
};
use wechat_calls::session::{
    independent_video_parameters, independent_voice_parameters, CallRpcNotSubmitted, IncomingPhase, NativeIncomingSession,
    PersonalTransport, TaskIds,
};
use wechat_protocol::{
    calls::{
        app_session::AppAuthority,
        host_policy::{is_reject_request, CallHostRoute},
        voice_offer::{VideoOfferOptions, VoiceOffer},
    },
    crypto, AccountLease, AccountState, NativeClient,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum DeclineOutcome {
    Declined,
    Ended,
    NotSubmitted,
    Unconfirmed,
}

struct Authority {
    lease: AccountLease,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    deadline: Instant,
    offer_current: Arc<AtomicBool>,
}

impl Authority {
    fn current(&self) -> bool {
        self.account_open.load(Ordering::Acquire)
            && self.foreground.load(Ordering::Acquire)
            && self.lease.current()
            && self.offer_current.load(Ordering::Acquire)
            && Instant::now() < self.deadline
    }
}

trait DeclineHost: PersonalTransport {
    fn current(&self) -> bool;
    fn reject_may_have_been_submitted(&self) -> bool;
}

struct Host<'a> {
    client: &'a NativeClient,
    runtime: &'a tokio::runtime::Runtime,
    permit: Arc<Authority>,
    next: Cell<usize>,
    reject_possible: Arc<AtomicBool>,
}

impl DeclineHost for Host<'_> {
    fn current(&self) -> bool {
        self.permit.current()
    }
    fn reject_may_have_been_submitted(&self) -> bool {
        self.reject_possible.load(Ordering::Acquire)
    }
}

fn route_for_step(step: usize, route: CallHostRoute, request: &[u8]) -> Result<bool> {
    Ok(match (step, route) {
        (0, CallHostRoute::AppAuth) | (1, CallHostRoute::RingingAck) => true,
        (2, CallHostRoute::Transfer) => is_reject_request(route, request)?,
        _ => false,
    })
}

impl PersonalTransport for Host<'_> {
    fn call_rpc(
        &self,
        state: &mut AccountState,
        route: CallHostRoute,
        request: &[u8],
    ) -> Result<Vec<u8>> {
        if !self.current() {
            return Err(CallRpcNotSubmitted.into());
        }
        let step = self.next.get();
        ensure!(
            route_for_step(step, route, request)?,
            "Wrong iOS call operation"
        );
        self.next.set(step + 1);
        let permit = self.permit.clone();
        let mutation = self.reject_possible.clone();
        let reply = self.runtime.block_on(self.client.call_rpc_guarded(
            route,
            request.to_vec(),
            move || {
                if !permit.current() {
                    return Err(CallRpcNotSubmitted.into());
                }
                if route == CallHostRoute::Transfer {
                    mutation.store(true, Ordering::Release);
                }
                Ok(())
            },
        ))?;
        // The canonical NativeClient adopts verified cookies itself. Do not
        // replace it with a second account writer for the call.
        let latest = self.client.export_account_state()?;
        ensure!(
            latest.own_username == state.own_username
                && latest.uin == state.uin
                && self.permit.lease.current(),
            "iOS call account retired"
        );
        *state = latest;
        Ok(reply)
    }
}

fn run(
    host: &impl DeclineHost,
    state: &mut AccountState,
    authority: AppAuthority,
    offer: DeclineOffer,
    caller: &str,
) -> DeclineOutcome {
    let mut action = || -> Result<DeclineOutcome> {
        if !host.current() {
            return Ok(DeclineOutcome::NotSubmitted);
        }
        let video = match offer.invite.room_type {
            Some(1) => true,
            Some(2) => false,
            _ => return Ok(DeclineOutcome::NotSubmitted),
        };
        let seed = crypto::random::<32>()?;
        let (mut parameters, media) = if video {
            (independent_video_parameters(false)?, VoiceOffer::from_owned_random_video(
                state.device.client_version, seed, VideoOfferOptions::default(),
            )?)
        } else {
            (independent_voice_parameters()?, VoiceOffer::from_owned_random(
                state.device.client_version, seed,
            )?)
        };
        parameters.apply_offer(&media);
        let base = u32::from_be_bytes(crypto::random::<4>()?) & 0x3fff_ffff;
        let mut incoming = NativeIncomingSession::authenticate(
            host,
            state,
            authority,
            base + 1,
            crypto::random::<32>()?,
            parameters,
            &offer.invite,
            caller,
        )?;
        incoming.ringing_ack_with_camera(
            host,
            state,
            authority,
            video,
            TaskIds {
                host: base + 2,
                sdk: base + 3,
            },
        )?;
        if incoming.phase() == IncomingPhase::Finished {
            return Ok(DeclineOutcome::Ended);
        }
        incoming.reject(
            host,
            state,
            authority,
            TaskIds {
                host: base + 4,
                sdk: base + 5,
            },
        )?;
        Ok(DeclineOutcome::Declined)
    };
    match action() {
        Ok(outcome) => outcome,
        Err(_) if host.reject_may_have_been_submitted() => DeclineOutcome::Unconfirmed,
        Err(_) => DeclineOutcome::NotSubmitted,
    }
}

pub(crate) fn decline(
    client: &NativeClient,
    runtime: &tokio::runtime::Runtime,
    expected: &str,
    caller: &str,
    generation: u64,
    owner: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    offer: DeclineOffer,
    restored_phone: bool,
) -> DeclineOutcome {
    let Ok(lease) = client.account_lease() else {
        return DeclineOutcome::NotSubmitted;
    };
    let mut permit = Arc::new(Authority {
        lease,
        account_open: owner,
        foreground,
        deadline: offer.deadline,
        offer_current: offer.current.clone(),
    });
    if !permit.current() {
        return DeclineOutcome::NotSubmitted;
    }
    let Ok(mut state) = client.export_account_state() else {
        return DeclineOutcome::NotSubmitted;
    };
    if state.own_username != expected || generation == 0 {
        return DeclineOutcome::NotSubmitted;
    }
    if restored_phone {
        let before = permit.clone();
        match crate::call_voice::refresh_phone_call_policy(
            CallHostRoute::AppAuth, runtime, client, &state, move || before.current(),
        ) {
            Ok(Some((fresh, lease))) => {
                permit = Arc::new(Authority {
                    lease,
                    account_open: permit.account_open.clone(),
                    foreground: permit.foreground.clone(),
                    deadline: permit.deadline,
                    offer_current: permit.offer_current.clone(),
                });
                state = fresh;
            }
            Ok(None) => {}
            Err(_) => return DeclineOutcome::NotSubmitted,
        }
    }
    if !permit.current() {
        return DeclineOutcome::NotSubmitted;
    }
    let authority = app_authority(&state, generation);
    let host = Host {
        client,
        runtime,
        permit,
        next: Cell::new(0),
        reject_possible: Arc::new(AtomicBool::new(false)),
    };
    run(&host, &mut state, authority, offer, caller)
}

pub(crate) fn app_authority(state: &AccountState, generation: u64) -> AppAuthority {
    let mut digest = Sha256::new();
    digest.update(b"iOS call owner");
    digest.update(generation.to_be_bytes());
    digest.update(state.uin.to_be_bytes());
    digest.update(state.own_username.as_bytes());
    digest.update(state.device.device_id.as_slice());
    // AccountLease, not this binding value, is the credential renewal fence.
    AppAuthority {
        account_generation: generation,
        logout_epoch: 0,
        credential_digest: digest.finalize().into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{collections::BTreeMap, time::Duration};
    use wechat_protocol::{
        calls::{app_frame::TaskFrame, incoming::InviteNotification, signaling::CallOperation},
        protobuf as p,
    };

    fn message(fields: &[Vec<u8>]) -> Vec<u8> {
        p::message(fields).unwrap()
    }

    fn reply(body: &[u8]) -> Vec<u8> {
        message(&[p::bytes(1, &[8, 0]), p::bytes(2, body)])
    }

    fn offer(video: bool) -> DeclineOffer {
        let invite = InviteNotification::decode(&message(&[
            p::uint(1, 7),
            p::uint(2, 9),
            p::uint(3, 0),
            p::uint(4, if video { 1 } else { 2 }),
            p::bytes(5, b"peer"),
            p::bytes(6, b"own"),
            p::bytes(7, b"peer"),
            p::bytes(8, b"own"),
            p::bytes(10, b"wechat"),
            p::bytes(11, b"voip-2p"),
            p::uint(12, 1),
        ]))
        .unwrap();
        DeclineOffer {
            prepared: false,
            invite,
            deadline: Instant::now() + Duration::from_secs(10),
            current: Arc::new(AtomicBool::new(true)),
        }
    }

    fn state() -> AccountState {
        AccountState {
            schema: 1,
            device: wechat_protocol::DeviceProfile {
                device_id: vec![b'x'; 16],
                device_type: "Synthetic".into(),
                client_version: -227271398,
            },
            uin: 1,
            own_username: "own".into(),
            cookie: vec![],
            session_key: vec![1; 16],
            request_key: vec![],
            response_key: vec![],
            auto_auth_key: vec![],
            key_info: vec![],
            database_password: vec![],
            auth_snapshot: Default::default(),
            long_host: "localhost".into(),
            short_host: "localhost".into(),
        }
    }

    struct Fixture {
        step: Cell<usize>,
        stop_before: usize,
        wrong_ack: bool,
        wrong_reject: bool,
    }

    impl DeclineHost for Fixture {
        fn current(&self) -> bool {
            self.step.get() < self.stop_before
        }
        fn reject_may_have_been_submitted(&self) -> bool {
            self.step.get() >= 3
        }
    }

    impl PersonalTransport for Fixture {
        fn call_rpc(
            &self,
            _: &mut AccountState,
            route: CallHostRoute,
            request: &[u8],
        ) -> Result<Vec<u8>> {
            let step = self.step.get();
            if !self.current() {
                return Err(CallRpcNotSubmitted.into());
            }
            assert!(route_for_step(step, route, request)?);
            self.step.set(step + 1);
            Ok(match step {
                0 => {
                    let auth = message(&[p::bytes(9, b"synthetic"), p::uint(11, 1)]);
                    let unify = message(&[p::bytes(2, &auth), p::bytes(3, &p::uint(1, 17))]);
                    reply(&message(&[p::bytes(1, &[8, 0]), p::bytes(2, &unify)]))
                }
                1 => reply(&p::bytes(
                    1,
                    &message(&[
                        p::uint(1, if self.wrong_ack { 19 } else { 7 }),
                        p::uint(2, 9),
                        p::uint(3, 0),
                        p::uint(4, 99),
                        p::bytes(5, b"ack"),
                    ]),
                )),
                2 => {
                    let body = message(&[
                        p::uint(1, 7),
                        p::uint(2, if self.wrong_reject { 20 } else { 9 }),
                    ]);
                    let frame = TaskFrame {
                        command: CallOperation::Reject.command_id(),
                        integers: BTreeMap::from([
                            (4, 0),
                            (7, 0),
                            (8, 0),
                            (21, 0),
                            (22, 17),
                            (23, 0),
                            (25, 0),
                            (26, 0),
                        ]),
                        strings: BTreeMap::new(),
                        payload: message(&[
                            p::bytes(1, &[8, 0]),
                            p::uint(2, 17),
                            p::bytes(3, &body),
                        ]),
                    }
                    .encode()?;
                    reply(&message(&[p::uint(1, 0), p::bytes(2, &frame)]))
                }
                _ => unreachable!("no retry, join, or extra command"),
            })
        }
    }

    #[test]
    fn ios_decline_uses_single_upstream_auth_ack_reject_and_reports_uncertainty() {
        for video in [false, true] {
            for (stop_before, wrong_ack, wrong_reject, expected_steps, outcome) in [
                (3, false, false, 3, DeclineOutcome::Declined),
                (0, false, false, 0, DeclineOutcome::NotSubmitted),
                (1, false, false, 1, DeclineOutcome::NotSubmitted),
                (2, false, false, 2, DeclineOutcome::NotSubmitted),
                (3, true, false, 2, DeclineOutcome::NotSubmitted),
                (3, false, true, 3, DeclineOutcome::Unconfirmed),
            ] {
                let host = Fixture {
                    step: Cell::new(0),
                    stop_before,
                    wrong_ack,
                    wrong_reject,
                };
                let authority = AppAuthority {
                    account_generation: 1,
                    logout_epoch: 0,
                    credential_digest: [4; 32],
                };
                assert_eq!(
                    run(&host, &mut state(), authority, offer(video), "peer"),
                    outcome
                );
                assert_eq!(host.step.get(), expected_steps);
            }
        }
        assert!(!route_for_step(1, CallHostRoute::Transfer, &[]).unwrap());
        assert!(!route_for_step(3, CallHostRoute::AppAuth, &[]).unwrap());
    }
}
