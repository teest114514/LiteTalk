//! Account-owned asynchronous protocol operations.
// This module defines or still uses the blocking APIs deprecated in 3.2;
// 4.0 removes them (#701).
#![allow(deprecated)]
use super::*;
use crate::transport::{MaybeSend, MaybeSync};

impl NativeClient {
    /// Fetch one sync page using the owned account. The application still owns
    /// command retention, projection and committing the returned cursor.
    pub async fn sync(&self, cursor: &[u8]) -> Result<crate::SyncBatch> {
        self.sync_scene(cursor, 6).await
    }

    pub async fn heartbeat(&self, cursor: &[u8]) -> Result<crate::Heartbeat> {
        self.heartbeat_with_decoder(cursor, || Ok(()), crate::wire::decode_heartbeat)
            .await
    }

    /// Request heartbeat hints only while the caller's receive scope remains
    /// valid at transport handoff. This does not fetch or commit messages.
    pub async fn heartbeat_guarded<F>(
        &self,
        cursor: &[u8],
        before_submit: F,
    ) -> Result<crate::Heartbeat>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.heartbeat_with_decoder(cursor, before_submit, crate::wire::decode_mobile_heartbeat)
            .await
    }

    async fn heartbeat_with_decoder<F>(
        &self,
        cursor: &[u8],
        before_submit: F,
        decode: fn(&[u8]) -> Result<crate::Heartbeat>,
    ) -> Result<crate::Heartbeat>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let cursor = cursor.to_vec();
        let now_secs = if let Some(transport) = &self.transport {
            transport.clock.unix_time_secs()?
        } else {
            #[cfg(not(target_arch = "wasm32"))]
            {
                crate::wire::unix_time()?
            }
            #[cfg(target_arch = "wasm32")]
            {
                anyhow::bail!("Native client has no async transport configured")
            }
        };
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    518,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/heartbeat"),
                    crate::wire::heartbeat_request_at(state, &cursor, now_secs)?,
                ))
            },
            move |_, reply| decode(&reply),
            before_submit,
        )
        .await
    }

    pub async fn sync_scene(&self, cursor: &[u8], scene: u32) -> Result<crate::SyncBatch> {
        self.sync_scene_guarded(cursor, scene, || Ok(())).await
    }

    /// Fetch one page with an app scope fence at the transport handoff.
    pub async fn sync_scene_guarded<F>(
        &self,
        cursor: &[u8],
        scene: u32,
        before_submit: F,
    ) -> Result<crate::SyncBatch>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let cursor_req = cursor.to_vec();
        let cursor_dec = cursor.to_vec();
        self.account_single_rpc_guarded(
            move |state| {
                ensure!([6, 7].contains(&scene), "Unsupported sync scene");
                let wire_cursor = if cursor_req.is_empty() {
                    &[0][..]
                } else {
                    &cursor_req[..]
                };
                Ok((
                    138,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/newsync"),
                    crate::wire::sync_request(wire_cursor, &state.device.device_type, scene)?,
                ))
            },
            move |_, reply| crate::wire::decode_sync(&reply, &cursor_dec),
            before_submit,
        )
        .await
    }

    pub async fn lookup_contacts(&self, usernames: &[String]) -> Result<crate::ContactLookup> {
        self.lookup_contacts_guarded(usernames, || Ok(())).await
    }

    /// Check the caller's authority immediately before the contact request is submitted.
    pub async fn lookup_contacts_guarded<F>(
        &self,
        usernames: &[String],
        before_submit: F,
    ) -> Result<crate::ContactLookup>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let usernames_req = usernames.to_vec();
        let usernames_dec = usernames.to_vec();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    182,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcontact"),
                    crate::wire::contact_request(state, &usernames_req)?,
                ))
            },
            move |_, reply| crate::wire::decode_contacts(&reply, &usernames_dec),
            before_submit,
        )
        .await
    }

    /// Fetch all contact labels for the signed-in account through CGI 639.
    pub async fn contact_labels_guarded<F>(
        &self,
        before_submit: F,
    ) -> Result<Vec<crate::wire::ContactLabel>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            |state| {
                Ok((
                    639,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcontactlabellist"),
                    crate::wire::contact_label_list_request(state)?,
                ))
            },
            |_, reply| crate::wire::decode_contact_label_list(&reply),
            before_submit,
        )
        .await
    }

    pub async fn lookup_room(&self, room_id: &str, version: u32) -> Result<crate::RoomRoster> {
        self.lookup_room_guarded(room_id, version, || Ok(())).await
    }

    /// Look up a room while the selected-account scope remains current.
    pub async fn lookup_room_guarded<F>(
        &self,
        room_id: &str,
        version: u32,
        before_submit: F,
    ) -> Result<crate::RoomRoster>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let room_req = room_id.to_owned();
        let room_dec = room_id.to_owned();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    551,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getchatroommemberdetail"),
                    crate::wire::room_request(state, &room_req, version)?,
                ))
            },
            move |_, reply| crate::wire::decode_room(&reply, &room_dec),
            before_submit,
        )
        .await
    }

    pub async fn init_contacts(
        &self,
        contact_sequence: u32,
        room_sequence: u32,
    ) -> Result<crate::InitContactPage> {
        self.init_contacts_guarded(contact_sequence, room_sequence, || Ok(()))
            .await
    }

    /// Fetch a contact inventory page while the caller's account scope is current.
    pub async fn init_contacts_guarded<F>(
        &self,
        contact_sequence: u32,
        room_sequence: u32,
        before_submit: F,
    ) -> Result<crate::InitContactPage>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    851,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/initcontact"),
                    crate::wire::init_contacts_request(
                        &state.own_username,
                        contact_sequence,
                        room_sequence,
                    )?,
                ))
            },
            move |_, reply| {
                let page = crate::wire::decode_init_contacts(&reply)?;
                ensure!(
                    !page.more
                        || page.contact_sequence != contact_sequence
                        || page.room_sequence != room_sequence,
                    "Contact bootstrap made no cursor progress"
                );
                Ok(page)
            },
            before_submit,
        )
        .await
    }

    pub async fn download_avatars(&self, usernames: &[String]) -> Result<Vec<crate::AvatarBytes>> {
        let usernames_req = usernames.to_vec();
        let usernames_dec = usernames.to_vec();
        self.account_single_rpc(
            move |state| {
                Ok((
                    123,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/batchgetheadimg"),
                    crate::wire::avatar_request(state, &usernames_req)?,
                ))
            },
            move |_, reply| crate::wire::decode_avatars(&reply, &usernames_dec),
        )
        .await
    }

    pub async fn download_voice_chunk(
        &self,
        server_message_id: u64,
        total_length: u32,
        offset: u32,
    ) -> Result<crate::VoiceChunk> {
        self.download_voice_chunk_guarded(server_message_id, total_length, offset, || Ok(()))
            .await
    }

    /// Read only while the embedding client owns the selected voice transfer.
    pub async fn download_voice_chunk_guarded<F>(
        &self,
        server_message_id: u64,
        total_length: u32,
        offset: u32,
        before_submit: F,
    ) -> Result<crate::VoiceChunk>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    128,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/downloadvoice"),
                    crate::wire::voice_request(state, server_message_id, total_length, offset)?,
                ))
            },
            move |_, reply| {
                crate::wire::decode_voice(&reply, server_message_id, total_length, offset)
            },
            before_submit,
        )
        .await
    }

    /// Fetch one chunk of an oversized application-message attachment through CGI 221.
    pub async fn download_app_attach_chunk(
        &self,
        request: &crate::AppAttachRequest,
    ) -> Result<crate::AppAttachChunk> {
        self.download_app_attach_chunk_guarded(request, || Ok(()))
            .await
    }

    /// Read only while the caller owns the lease for the selected message.
    pub async fn download_app_attach_chunk_guarded<F>(
        &self,
        request: &crate::AppAttachRequest,
        before_submit: F,
    ) -> Result<crate::AppAttachChunk>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let req_build = request.clone();
        let req_dec = request.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    221,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/downloadappattach"),
                    crate::wire::app_attach_request(state, &req_build)?,
                ))
            },
            move |_, reply| crate::wire::decode_app_attach(&reply, &req_dec),
            before_submit,
        )
        .await
    }

    pub async fn cdn_config(&self) -> Result<crate::media::CdnConfig> {
        self.cdn_config_guarded(|| Ok(())).await
    }

    /// Obtain ordinary CDN download configuration while this read is still authorized.
    pub async fn cdn_config_guarded<F>(&self, before_submit: F) -> Result<crate::media::CdnConfig>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            |state| {
                Ok((
                    379,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcdndns"),
                    crate::protobuf::bytes(
                        1,
                        &crate::wire::base_request(&state.device, state.uin, 0)?,
                    ),
                ))
            },
            |state, reply| crate::media::decode_cdn_config(&reply, state),
            before_submit,
        )
        .await
    }

    pub async fn large_cdn_config(
        &self,
        route: crate::media::LargeCdnRoute,
    ) -> Result<crate::media::CdnConfig> {
        self.large_cdn_config_guarded(route, || Ok(())).await
    }

    /// Obtain a large-object route only while the exact caller read is authorized.
    pub async fn large_cdn_config_guarded<F>(
        &self,
        route: crate::media::LargeCdnRoute,
        before_submit: F,
    ) -> Result<crate::media::CdnConfig>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            |state| {
                Ok((
                    379,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcdndns"),
                    crate::protobuf::bytes(
                        1,
                        &crate::wire::base_request(&state.device, state.uin, 0)?,
                    ),
                ))
            },
            move |state, reply| crate::media::decode_large_cdn_config(&reply, state, route),
            before_submit,
        )
        .await
    }

    pub async fn group_inventory(&self, cursor: &[u8]) -> Result<crate::GroupMetadataPage> {
        let cursor_req = cursor.to_vec();
        let cursor_dec = cursor.to_vec();
        self.account_single_rpc(
            move |state| {
                Ok((
                    15595,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/syncsimplechatroomdata"),
                    crate::group_inventory_request(state, &cursor_req)?,
                ))
            },
            move |_, reply| {
                let page = crate::decode_group_inventory(&reply)?;
                ensure!(
                    !page.more || page.next_cursor.as_deref() != Some(cursor_dec.as_slice()),
                    "Group metadata made no cursor progress"
                );
                Ok(page)
            },
        )
        .await
    }

    pub async fn lookup_contacts_raw(&self, usernames: &[String]) -> Result<Vec<u8>> {
        let usernames = usernames.to_vec();
        self.account_single_rpc(
            move |state| {
                Ok((
                    182,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcontact"),
                    crate::wire::contact_request(state, &usernames)?,
                ))
            },
            |_, reply| {
                ensure!(
                    reply.len() <= crate::MAX_MESSAGE_BYTES,
                    "Contact response exceeds bound"
                );
                Ok(reply)
            },
        )
        .await
    }

    pub async fn lookup_contacts_receipt(
        &self,
        usernames: &[String],
    ) -> Result<crate::MetadataReply<crate::ContactLookup>> {
        let usernames_req = usernames.to_vec();
        let usernames_dec = usernames.to_vec();
        self.account_single_rpc(
            move |state| {
                Ok((
                    182,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getcontact"),
                    crate::wire::contact_request(state, &usernames_req)?,
                ))
            },
            move |_, raw| {
                ensure!(
                    raw.len() <= crate::MAX_MESSAGE_BYTES,
                    "Contact response exceeds bound"
                );
                Ok(crate::MetadataReply {
                    value: crate::wire::decode_contacts(&raw, &usernames_dec)?,
                    raw,
                })
            },
        )
        .await
    }

    pub async fn lookup_room_receipt(
        &self,
        room_id: &str,
        version: u32,
    ) -> Result<crate::MetadataReply<crate::RoomRoster>> {
        let room_req = room_id.to_owned();
        let room_dec = room_id.to_owned();
        self.account_single_rpc(
            move |state| {
                Ok((
                    551,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getchatroommemberdetail"),
                    crate::wire::room_request(state, &room_req, version)?,
                ))
            },
            move |_, raw| {
                Ok(crate::MetadataReply {
                    value: crate::wire::decode_room(&raw, &room_dec)?,
                    raw,
                })
            },
        )
        .await
    }

    pub async fn lookup_room_raw(&self, room_id: &str, version: u32) -> Result<Vec<u8>> {
        let room_id = room_id.to_owned();
        self.account_single_rpc(
            move |state| {
                Ok((
                    551,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getchatroommemberdetail"),
                    crate::wire::room_request(state, &room_id, version)?,
                ))
            },
            |_, raw| Ok(raw),
        )
        .await
    }

    pub async fn init_contacts_receipt(
        &self,
        contact_sequence: u32,
        room_sequence: u32,
    ) -> Result<crate::MetadataReply<crate::InitContactPage>> {
        self.account_single_rpc(
            move |state| {
                Ok((
                    851,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/initcontact"),
                    crate::wire::init_contacts_request(
                        &state.own_username,
                        contact_sequence,
                        room_sequence,
                    )?,
                ))
            },
            move |_, raw| {
                let value = crate::wire::decode_init_contacts(&raw)?;
                ensure!(
                    !value.more
                        || value.contact_sequence != contact_sequence
                        || value.room_sequence != room_sequence,
                    "Contact bootstrap made no cursor progress"
                );
                Ok(crate::MetadataReply { value, raw })
            },
        )
        .await
    }

    pub async fn group_detail_raw(&self, group_id: &str) -> Result<Vec<u8>> {
        self.group_detail_raw_guarded(group_id, || Ok(())).await
    }

    async fn group_detail_raw_guarded<F>(&self, group_id: &str, before_submit: F) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let group_id = group_id.to_owned();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    223,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/getchatroominfodetail"),
                    crate::group_detail_request(state, &group_id)?,
                ))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }

    /// Read group detail using the existing scope-bound request and decoder.
    pub async fn group_detail_guarded<F>(
        &self,
        group_id: &str,
        before_submit: F,
    ) -> Result<crate::GroupDetail>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let raw = self
            .group_detail_raw_guarded(group_id, before_submit)
            .await?;
        let fields = crate::protobuf::decode(&raw)?;
        crate::ServiceRejected::check(
            crate::Service::GroupMetadata,
            crate::protobuf::base_code(&fields)?,
        )?;
        crate::decode_group_detail(&raw, group_id)
    }

    pub async fn group_mutation_raw(&self, request: &crate::GroupRpc) -> Result<Vec<u8>> {
        let request = request.clone();
        self.account_single_rpc(
            move |_| {
                super::super::group_mutation::validate_group_rpc(&request)?;
                Ok((request.cgi, Cow::Owned(request.path), request.body))
            },
            |_, raw| Ok(raw),
        )
        .await
    }

    /// Reuse the ordinary create command against the current account snapshot.
    /// The caller must journal admission and must not retry an unknown outcome.
    pub async fn create_chatroom_guarded<F>(
        &self,
        members: &[String],
        name: Option<&str>,
        before_submit: F,
    ) -> Result<crate::GroupMutationReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let requested = members.to_vec();
        let action = crate::GroupMutation::Create {
            members: requested.clone(),
            name: name.map(str::to_owned),
        };
        self.account_single_rpc_guarded(
            move |state| {
                let mut requests = crate::group_mutation_requests(state, &action, false)?;
                anyhow::ensure!(requests.len() == 1, "invalid_group_creation_request_count");
                let request = requests.remove(0);
                super::super::group_mutation::validate_group_rpc(&request)?;
                Ok((request.cgi, Cow::Owned(request.path), request.body))
            },
            move |_, raw| super::super::group_mutation::decode_group_creation(&raw, &requested),
            before_submit,
        )
        .await
    }

    /// Submit exactly one ordinary room edit (rename, members, own name or
    /// clear announcement) using the
    /// existing account-bound builder and decoder. The caller proves room and
    /// participant scope and must reconcile uncertain results without replay.
    pub async fn edit_chatroom_guarded<F>(
        &self,
        action: &crate::GroupMutation,
        before_submit: F,
    ) -> Result<crate::GroupMutationReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        use super::super::group_mutation::{edit_room_reply_shape, validate_group_rpc};
        let (shape, requested) = edit_room_reply_shape(action)
            .map_err(|error| error.context(NativeRequestNotSubmitted))?;
        let expected_cgi = shape.cgi;
        let action = action.clone();
        self.account_single_rpc_guarded(
            move |state| {
                (|| {
                    let mut requests = crate::group_mutation_requests(state, &action, false)?;
                    anyhow::ensure!(requests.len() == 1, "invalid_room_edit_request_count");
                    let rpc = requests.remove(0);
                    anyhow::ensure!(rpc.cgi == expected_cgi, "invalid_room_edit_shape");
                    validate_group_rpc(&rpc)?;
                    Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
                })()
                .map_err(|error: anyhow::Error| error.context(NativeRequestNotSubmitted))
            },
            move |_, raw| crate::decode_group_mutation(&shape, &raw, &requested),
            before_submit,
        )
        .await
    }

    /// Execute the existing ordinary room departure in order. A known
    /// cleanup rejection does not preclude Quit; any unknown result, ended
    /// authorization or lost fence stops progression. The caller journals the
    /// whole operation before entry, then never replays an ambiguous departure.
    pub async fn leave_chatroom_guarded<F>(
        &self,
        room: &str,
        before_step: F,
    ) -> Result<crate::GroupMutationReply>
    where
        F: Fn() -> Result<()> + Clone + MaybeSend + 'static,
    {
        use super::super::group_mutation::{validate_group_rpc, LEAVE_ROOM_OPCODES};
        for (step, opcode) in LEAVE_ROOM_OPCODES.into_iter().enumerate() {
            let action = crate::GroupMutation::Leave {
                group_id: room.to_owned(),
            };
            let guard = before_step.clone();
            let reply_shape = crate::GroupRpc {
                cgi: 681,
                opcode: Some(opcode),
                path: String::new(),
                body: vec![],
            };
            let result = self
                .account_single_rpc_guarded(
                    move |state| {
                        (|| {
                            let requests = crate::group_mutation_requests(state, &action, false)?;
                            ensure!(
                                requests.len() == LEAVE_ROOM_OPCODES.len(),
                                "invalid_room_departure_request_count"
                            );
                            let request = requests
                                .into_iter()
                                .nth(step)
                                .context("missing_room_departure_step")?;
                            ensure!(
                                request.cgi == 681 && request.opcode == Some(opcode),
                                "invalid_room_departure_step"
                            );
                            validate_group_rpc(&request)?;
                            Ok((request.cgi, Cow::Owned(request.path), request.body))
                        })()
                        .map_err(|error: anyhow::Error| error.context(NativeRequestNotSubmitted))
                    },
                    move |_, raw| crate::decode_group_mutation(&reply_shape, &raw, &[]),
                    guard,
                )
                .await;
            match result {
                Ok(reply)
                    if reply.uncertain
                        || reply.service_code == crate::ServiceRejected::SESSION_REJECTED
                        || reply
                            .command_results
                            .contains(&crate::ServiceRejected::SESSION_REJECTED)
                        || step + 1 == LEAVE_ROOM_OPCODES.len() =>
                {
                    return Ok(reply)
                }
                Ok(_) => {}
                Err(error) if step == 0 || crate::is_session_rejected(&error) => return Err(error),
                // Earlier commands may have settled. Do not let a local
                // failure of a later step classify the operation as unsent.
                Err(_) => anyhow::bail!("room_departure_outcome_unknown"),
            }
        }
        unreachable!("room departure has three protocol steps")
    }

    /// Apply one upstream mute or pin change against the caller's fresh contact
    /// proof. A folded room may require an additional verified oplog command.
    /// Never retry an ambiguous request or represent a partial write as unsent.
    pub async fn set_thread_preference_guarded<F>(
        &self,
        record: &crate::wire::ContactRecord,
        action: &crate::GroupMutation,
        before_step: F,
    ) -> Result<crate::GroupMutationReply>
    where
        F: Fn() -> Result<()> + Clone + MaybeSend + 'static,
    {
        use super::super::group_mutation::validate_group_rpc;
        let prepare = || {
            ensure!(
                action.target() == Some(record.username.as_str()),
                "thread_preference_target_mismatch"
            );
            let flags = crate::thread_preference_flags(record)?;
            let group = record.username.ends_with("@chatroom");
            let folded = if group {
                flags.group_folded.context("thread_fold_state_unknown")?
            } else {
                false
            };
            let (opcodes, saved_requests) = match action {
                crate::GroupMutation::Pin { pinned, .. } => {
                    ensure!(flags.pinned.is_some(), "thread_pin_state_unknown");
                    let requests = crate::contact_pinning_requests(record, *pinned)?;
                    let opcodes = if group && *pinned && folded {
                        vec![74, 2]
                    } else {
                        vec![2]
                    };
                    (opcodes, Some(requests))
                }
                crate::GroupMutation::Mute { muted, .. } => {
                    ensure!(flags.muted.is_some(), "thread_mute_state_unknown");
                    if group {
                        (
                            if !*muted && folded {
                                vec![20, 74]
                            } else {
                                vec![20]
                            },
                            None,
                        )
                    } else {
                        (
                            vec![2],
                            Some(vec![crate::contact_notification_request(record, *muted)?]),
                        )
                    }
                }
                _ => anyhow::bail!("unsupported_thread_preference"),
            };
            ensure!(
                saved_requests
                    .as_ref()
                    .is_none_or(|requests| requests.len() == opcodes.len()),
                "invalid_thread_preference_request_count"
            );
            Ok((opcodes, saved_requests, folded))
        };
        let (opcodes, saved_requests, folded) =
            prepare().map_err(|error: anyhow::Error| error.context(NativeRequestNotSubmitted))?;
        let total = opcodes.len();
        for (step, opcode) in opcodes.into_iter().enumerate() {
            let guard = before_step.clone();
            let saved = saved_requests.as_ref().and_then(|r| r.get(step)).cloned();
            let action = action.clone();
            let shape = crate::GroupRpc {
                cgi: 681,
                opcode: Some(opcode),
                path: String::new(),
                body: vec![],
            };
            let result = self
                .account_single_rpc_guarded(
                    move |state| {
                        (|| {
                            action.validate(&state.own_username)?;
                            let rpc = if let Some(rpc) = saved {
                                rpc
                            } else {
                                let requests =
                                    crate::group_mutation_requests(state, &action, folded)?;
                                ensure!(
                                    requests.len() == total,
                                    "invalid_thread_preference_request_count"
                                );
                                requests
                                    .into_iter()
                                    .nth(step)
                                    .context("missing_thread_preference_step")?
                            };
                            ensure!(
                                rpc.cgi == 681 && rpc.opcode == Some(opcode),
                                "invalid_thread_preference_step"
                            );
                            validate_group_rpc(&rpc)?;
                            Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
                        })()
                        .map_err(|error: anyhow::Error| error.context(NativeRequestNotSubmitted))
                    },
                    move |_, raw| crate::decode_group_mutation(&shape, &raw, &[]),
                    guard,
                )
                .await;
            match result {
                Ok(reply)
                    if step == 0 && !reply.accepted
                        || reply.uncertain
                        || reply.service_code == crate::ServiceRejected::SESSION_REJECTED
                        || reply
                            .command_results
                            .contains(&crate::ServiceRejected::SESSION_REJECTED) =>
                {
                    return Ok(reply)
                }
                Ok(reply) if step + 1 == total && reply.accepted => return Ok(reply),
                Ok(_) if step + 1 < total => {}
                Err(error) if step == 0 || crate::is_session_rejected(&error) => return Err(error),
                _ => anyhow::bail!("thread_preference_partial_or_unknown"),
            }
        }
        unreachable!("supported thread preference has at least one command")
    }

    pub async fn recall_message(
        &self,
        request: &crate::MessageRecall,
    ) -> Result<crate::MessageRecallReply> {
        self.recall_message_guarded(request, || Ok(())).await
    }

    /// Submit the existing recall command once while the caller owns its lease.
    pub async fn recall_message_guarded<F>(
        &self,
        request: &crate::MessageRecall,
        before_submit: F,
    ) -> Result<crate::MessageRecallReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let request = request.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    super::super::revoke::CGI,
                    Cow::Borrowed(super::super::revoke::PATH),
                    super::super::revoke::request(state, &request)?,
                ))
            },
            |_, raw| super::super::revoke::response(&raw),
            before_submit,
        )
        .await
    }

    pub async fn notify_read_session(
        &self,
        notification: &crate::SessionReadNotification,
    ) -> Result<crate::SessionReadReply> {
        self.notify_read_session_guarded(notification, || Ok(()))
            .await
    }

    /// Notify WeChat about this exact conversation boundary once. The caller
    /// journals admission and rechecks its selected account at handoff.
    pub async fn notify_read_session_guarded<F>(
        &self,
        notification: &crate::SessionReadNotification,
        before_submit: F,
    ) -> Result<crate::SessionReadReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let notification = notification.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    super::super::status_notify::CGI,
                    Cow::Borrowed(super::super::status_notify::PATH),
                    super::super::status_notify::request(state, &notification)
                        .map_err(|error| error.context(NativeRequestNotSubmitted))?,
                ))
            },
            |_, raw| super::super::status_notify::response(&raw),
            before_submit,
        )
        .await
    }

    pub async fn contact_sync(
        &self,
        cursor: &[u8],
        message_cursor: &[u8],
        continuation: bool,
    ) -> Result<crate::contact_sync::ContactSyncBatch> {
        self.contact_sync_guarded(cursor, message_cursor, continuation, || Ok(()))
            .await
    }

    /// Read one page of the independent contact cursor under a caller-owned fence.
    pub async fn contact_sync_guarded<F>(
        &self,
        cursor: &[u8],
        message_cursor: &[u8],
        continuation: bool,
        before_submit: F,
    ) -> Result<crate::contact_sync::ContactSyncBatch>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let cursor = cursor.to_vec();
        let message_cursor = message_cursor.to_vec();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    8674,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/contactsync"),
                    crate::contact_sync::request(state, &cursor, &message_cursor, continuation)?,
                ))
            },
            |_, raw| crate::contact_sync::decode(&raw),
            before_submit,
        )
        .await
    }

    pub async fn send_share(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        content: &str,
    ) -> Result<crate::media_send::MediaSendResult> {
        self.send_share_guarded(destination, client_id, created_at, content, || Ok(()))
            .await
    }

    /// Send existing link-card XML after checking the caller's current account lease.
    pub async fn send_share_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        content: &str,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let (destination, client_id_req, client_id_dec, content) = (
            destination.to_owned(),
            client_id.to_owned(),
            client_id.to_owned(),
            content.to_owned(),
        );
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    222,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendappmsg"),
                    crate::media_send::share_send_request(
                        state,
                        &destination,
                        &client_id_req,
                        created_at,
                        &content,
                    )?,
                ))
            },
            move |_, raw| crate::media_send::decode_file_send(&raw, &client_id_dec),
            before_submit,
        )
        .await
    }

    pub async fn send_quote(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        content: &str,
        source: Option<&str>,
    ) -> Result<crate::media_send::MediaSendResult> {
        self.send_quote_guarded(destination, client_id, created_at, content, source, || {
            Ok(())
        })
        .await
    }

    /// Submit a quote with a final authorization check immediately before
    /// transport handoff. No automatic renewal or retry is performed.
    pub async fn send_quote_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        content: &str,
        source: Option<&str>,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let (destination, client_id_req, client_id_dec, content) = (
            destination.to_owned(),
            client_id.to_owned(),
            client_id.to_owned(),
            content.to_owned(),
        );
        let source = source.map(str::to_owned);
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    222,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendappmsg"),
                    crate::quote_send::quote_send_request_with_source(
                        state,
                        &destination,
                        &client_id_req,
                        created_at,
                        &content,
                        source.as_deref(),
                    )?,
                ))
            },
            move |_, raw| crate::media_send::decode_file_send(&raw, &client_id_dec),
            before_submit,
        )
        .await
    }

    pub async fn reserve_file_upload(
        &self,
        destination: &str,
        progress_client_id: &str,
        file_name: &str,
        plaintext_bytes: usize,
        md5: &str,
    ) -> Result<crate::file_upload::FileUploadReservation> {
        self.reserve_file_upload_guarded(
            destination,
            progress_client_id,
            file_name,
            plaintext_bytes,
            md5,
            || Ok(()),
        )
        .await
    }

    /// Reserve this file once. Recheck the caller's scope at handoff.
    /// An unknown outcome is not authorization to submit again.
    pub async fn reserve_file_upload_guarded<F>(
        &self,
        destination: &str,
        progress_client_id: &str,
        file_name: &str,
        plaintext_bytes: usize,
        md5: &str,
        before_submit: F,
    ) -> Result<crate::file_upload::FileUploadReservation>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let (destination, progress_client_id, file_name, md5) = (
            destination.to_owned(),
            progress_client_id.to_owned(),
            file_name.to_owned(),
            md5.to_owned(),
        );
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    6691,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendfileuploadmsg"),
                    crate::file_upload::file_upload_request(
                        state,
                        &destination,
                        &progress_client_id,
                        &file_name,
                        plaintext_bytes,
                        &md5,
                    )
                    .map_err(|error| error.context(NativeRequestNotSubmitted))?,
                ))
            },
            |_, raw| crate::file_upload::decode_file_upload_reservation(&Zeroizing::new(raw)),
            before_submit,
        )
        .await
    }

    pub async fn send_file(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        upload: &crate::media::UploadedMedia,
        reservation: Option<&crate::file_upload::FileUploadReservation>,
    ) -> Result<crate::media_send::MediaSendResult> {
        let (destination_req, destination_dec, client_id_req, client_id_dec) = (
            destination.to_owned(),
            destination.to_owned(),
            client_id.to_owned(),
            client_id.to_owned(),
        );
        let upload_req = upload.clone();
        let aes_key = upload.descriptor.aes_key.clone();
        let has_reservation = reservation.is_some();
        let reservation = reservation.cloned();
        self.account_single_rpc(
            move |state| {
                Ok((
                    222,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendappmsg"),
                    crate::media_send::file_send_request_with_reservation(
                        state,
                        &destination_req,
                        &client_id_req,
                        created_at,
                        &upload_req,
                        reservation.as_ref(),
                    )?,
                ))
            },
            move |state, raw| {
                if has_reservation {
                    crate::media_send::decode_file_send_correlated(
                        &raw,
                        &client_id_dec,
                        &state.own_username,
                        &destination_dec,
                        &aes_key,
                    )
                } else {
                    crate::media_send::decode_file_send(&raw, &client_id_dec)
                }
            },
        )
        .await
    }

    /// Submit an ordinary CDN file without a reservation. Check the caller's
    /// authorization at handoff, and require the full scoped receipt rather
    /// than treating an uncorrelated service response as delivery.
    pub async fn send_ordinary_file_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        upload: &crate::media::UploadedMedia,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_correlated_file_guarded(
            destination,
            client_id,
            created_at,
            upload,
            None,
            before_submit,
        )
        .await
    }

    /// Submit a verified file to the exact reserved conversation, using the
    /// correlated upstream receipt and the caller's before-handoff fence.
    pub async fn send_reserved_file_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        upload: &crate::media::UploadedMedia,
        reservation: &crate::file_upload::FileUploadReservation,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_correlated_file_guarded(
            destination,
            client_id,
            created_at,
            upload,
            Some(reservation),
            before_submit,
        )
        .await
    }

    async fn send_correlated_file_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        upload: &crate::media::UploadedMedia,
        reservation: Option<&crate::file_upload::FileUploadReservation>,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let recipient = destination.to_owned();
        let recipient_reply = recipient.clone();
        let client = client_id.to_owned();
        let client_reply = client.clone();
        let key = zeroize::Zeroizing::new(upload.descriptor.aes_key.clone());
        let upload = upload.clone();
        let reservation = reservation.cloned();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    222,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendappmsg"),
                    crate::media_send::file_send_request_with_reservation(
                        state,
                        &recipient,
                        &client,
                        created_at,
                        &upload,
                        reservation.as_ref(),
                    )
                    .map_err(|error| error.context(NativeRequestNotSubmitted))?,
                ))
            },
            // The upload key is secret, including when the exchange fails.
            {
                move |state, raw| {
                    crate::media_send::decode_file_send_correlated(
                        &raw,
                        &client_reply,
                        &state.own_username,
                        &recipient_reply,
                        &key,
                    )
                }
            },
            before_submit,
        )
        .await
    }

    /// Submit the uploaded standard and thumbnail copies, including an original when present.
    pub async fn send_image(
        &self,
        destination: &str,
        client_id: &str,
        upload: &crate::media::UploadedImage,
    ) -> Result<crate::media_send::MediaSendResult> {
        self.send_image_guarded(destination, client_id, upload, || Ok(()))
            .await
    }

    /// Submit a CDN image only if the caller still authorizes at RPC handoff.
    /// No retry is performed.
    pub async fn send_image_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        upload: &crate::media::UploadedImage,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let (destination_req, destination_dec, client_id_req, client_id_dec) = (
            destination.to_owned(),
            destination.to_owned(),
            client_id.to_owned(),
            client_id.to_owned(),
        );
        let upload = upload.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    110,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/uploadmsgimg"),
                    crate::media_send::image_send_request(
                        state,
                        &destination_req,
                        &client_id_req,
                        &upload,
                    )?,
                ))
            },
            move |state, raw| {
                crate::media_send::decode_image_send(
                    &raw,
                    &client_id_dec,
                    &state.own_username,
                    &destination_dec,
                )
            },
            before_submit,
        )
        .await
    }

    pub async fn send_video(
        &self,
        destination: &str,
        client_id: &str,
        upload: &crate::media::UploadedVideo,
        play_seconds: u32,
    ) -> Result<crate::media_send::MediaSendResult> {
        self.send_video_guarded(destination, client_id, upload, play_seconds, || Ok(()))
            .await
    }

    /// Check the caller's authorization before the final video RPC handoff.
    pub async fn send_video_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        upload: &crate::media::UploadedVideo,
        play_seconds: u32,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let (destination, client_id_req, client_id_dec) = (
            destination.to_owned(),
            client_id.to_owned(),
            client_id.to_owned(),
        );
        let upload = upload.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    149,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/uploadvideo"),
                    crate::media_send::video_send_request(
                        state,
                        &destination,
                        &client_id_req,
                        &upload,
                        play_seconds,
                    )?,
                ))
            },
            move |_, raw| crate::media_send::decode_video_send(&raw, &client_id_dec),
            before_submit,
        )
        .await
    }

    pub async fn send_voice(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        duration_ms: u32,
        encoded: &[u8],
    ) -> Result<crate::media_send::MediaSendResult> {
        if self.transport.is_some() {
            return self
                .send_voice_guarded(
                    destination,
                    client_id,
                    created_at,
                    duration_ms,
                    encoded,
                    || Ok(()),
                )
                .await;
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            let (destination, client_id) = (destination.to_owned(), client_id.to_owned());
            let encoded = encoded.to_vec();
            self.account_request(move |transport, state, _| {
                transport.send_voice_snapshot(
                    state,
                    &destination,
                    &client_id,
                    created_at,
                    duration_ms,
                    &encoded,
                )
            })
            .await
        }
        #[cfg(target_arch = "wasm32")]
        {
            let _ = (destination, client_id, created_at, duration_ms, encoded);
            anyhow::bail!("Native client has no async transport configured")
        }
    }

    /// Submit the note ranges using the existing correlated uploader.
    /// Recheck authorization before each range; do not retry an uncertain send.
    pub async fn send_voice_guarded<F>(
        &self,
        destination: &str,
        client_id: &str,
        created_at: u32,
        duration_ms: u32,
        encoded: &[u8],
        mut before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnMut() -> Result<()> + MaybeSend + 'static,
    {
        let transport = self
            .transport
            .clone()
            .ok_or_else(|| anyhow::anyhow!("Native client has no async transport configured"))?;
        let owner = self.owned_account()?.clone();
        let (exchange, mut state) = owner
            .begin()
            .map_err(|error| error.context(NativeRequestNotSubmitted))?;
        let options = self.options.clone();
        let (destination, client_id) = (destination.to_owned(), client_id.to_owned());
        let encoded = Zeroizing::new(encoded.to_vec());
        run_detached_exchange(&transport.clone(), move |cancellation| async move {
            let mut prior_admission = false;
            let mut handed_off = false;
            let result = async {
                let mut upload = crate::media_send::VoiceUpload::new(
                    &destination,
                    &client_id,
                    created_at,
                    duration_ms,
                    &encoded,
                )?;
                loop {
                    let request = Zeroizing::new(upload.request(&state)?);
                    let reply = Self::async_authenticated_rpc_step(
                        &options,
                        &transport,
                        &owner.short_link,
                        &exchange,
                        &cancellation,
                        &mut state,
                        &mut prior_admission,
                        127,
                        "/cgi-bin/micromsg-bin/uploadvoice",
                        &request,
                        || {
                            before_submit().map_err(|error| {
                                if handed_off {
                                    error
                                } else {
                                    error.context(NativeRequestNotSubmitted)
                                }
                            })?;
                            handed_off = true;
                            Ok(())
                        },
                    )
                    .await?;
                    if let Some(done) = upload.accept_reply(&reply)? {
                        return Ok(done);
                    }
                }
            }
            .await;
            finish_account_exchange(exchange, &state, result)
        })
        .await
    }

    /// Explicitly renew this account once. Concurrent requests from the prior
    /// credential generation cannot submit or adopt responses after acceptance.
    /// There is no QR fallback and no retry after an uncertain auth outcome.
    pub async fn renew_session(&self, computer_name: &str) -> Result<()> {
        self.renew_session_guarded(computer_name, || Ok(())).await
    }

    /// Renew once, with an embedding-app fence checked immediately before
    /// every authentication handoff and before adopting accepted credentials.
    pub async fn renew_session_guarded<F>(&self, computer_name: &str, allowed: F) -> Result<()>
    where
        F: Fn() -> Result<()> + MaybeSend + MaybeSync + 'static,
    {
        allowed().map_err(|error| error.context(NativeRequestNotSubmitted))?;
        let (exchange, state) = self.owned_account()?.begin()?;
        if let Some(transport) = self.transport.clone() {
            let options = self.options.clone();
            let computer_name = computer_name.to_owned();
            return run_detached_exchange(&transport.clone(), move |cancellation| async move {
                state.validate()?;
                let inner = crate::crypto::Ecdh::generate_for(crate::crypto::Curve::P224)?;
                let request = Zeroizing::new(crate::wire::auto_auth(
                    &state,
                    &inner.public()?,
                    &computer_name,
                )?);
                let mut long = state.long_host.clone();
                let mut short = state.short_host.clone();
                let mut cookie = state.cookie.clone();
                for redirected in 0..=1 {
                    if redirected == 0 {
                        allowed().map_err(|error| error.context(NativeRequestNotSubmitted))?;
                    } else {
                        allowed()?;
                    }
                    let (reply, next_cookie, _) = Self::prelogin_rpc_async_options(
                        &options,
                        &transport,
                        &long,
                        &short,
                        763,
                        "/cgi-bin/micromsg-bin/secautoauth",
                        &request,
                        &cookie,
                        &state.auto_auth_key,
                        None,
                        || {
                            let check = (|| {
                                ensure!(
                                    !cancellation.load(Ordering::Acquire),
                                    "Account authentication cancelled before submission"
                                );
                                allowed()?;
                                exchange.check()
                            })();
                            if redirected == 0 {
                                check.map_err(|error| error.context(NativeRequestNotSubmitted))
                            } else {
                                check
                            }
                        },
                    )
                    .await?;
                    let fields = crate::protobuf::decode(&reply)?;
                    let code = crate::protobuf::base_code(&fields)?;
                    if code == -301 && redirected == 0 {
                        (long, short) = super::super::redirect(&fields)?;
                        allowed()?;
                        exchange.check()?;
                        ensure!(
                            !cancellation.load(Ordering::Acquire),
                            "Account authentication cancelled"
                        );
                        transport
                            .streams
                            .prepare_authenticated_region(&long, &short)
                            .await?;
                        cookie = next_cookie;
                        continue;
                    }
                    crate::errors::ServiceRejected::check(
                        crate::errors::Service::AutomaticAuthentication,
                        code,
                    )?;
                    let mut next = super::super::reduce_auth(
                        &reply,
                        Some(&state),
                        &inner,
                        &state.device,
                        &next_cookie,
                    )?;
                    next.long_host = long;
                    next.short_host = short;
                    next.validate()?;
                    allowed()?;
                    return exchange.accept_credentials(next);
                }
                anyhow::bail!("AutoAuth redirect limit reached");
            })
            .await;
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            let exchange = Arc::new(exchange);
            let computer_name = computer_name.to_owned();
            let options = self.options.clone();
            let cancellation = Arc::new(AtomicBool::new(false));
            let _cancel_on_drop = CancelOnDrop(cancellation.clone());
            tokio::task::spawn_blocking(move || {
                let mut transport = NativeClient::new(options)?;
                let submission_exchange = exchange.clone();
                let allowed = Arc::new(allowed);
                let before_submit = allowed.clone();
                transport.submission_guard = Some(Arc::new(move || {
                    ensure!(
                        !cancellation.load(Ordering::Acquire),
                        "Account authentication cancelled before submission"
                    );
                    before_submit()?;
                    submission_exchange.check()
                }));
                let returned = transport.renew_session_snapshot(&state, &computer_name)?;
                allowed()?;
                exchange.accept_credentials(returned)
            })
            .await
            .context("Account authentication worker failed")?
        }
        #[cfg(target_arch = "wasm32")]
        {
            let _ = (exchange, state, computer_name);
            anyhow::bail!("Native client has no async transport configured")
        }
    }

    /// Fence admission, drain prior requests, then submit logout at most once.
    /// The owner stays stopped after rejection, cancellation or uncertainty;
    /// this operation does not revoke remembered-device trust or delete profiles.
    pub async fn logout(&self) -> Result<crate::LogoutReply> {
        self.prepare_logout()?.submit().await
    }

    /// Submit one text message without automatic renewal or retry. Inspect both
    /// receipt correlation fields and acceptance before reporting success.
    pub async fn send_text(
        &self,
        destination: &str,
        content: &str,
        options: TextSendOptions,
    ) -> Result<crate::TextSendResult> {
        self.send_text_guarded(destination, content, options, || Ok(()))
            .await
    }

    /// Submit one text message with a final pre-submission guard invoked right
    /// before transport handoff. No automatic renewal or retry is performed.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn send_text_guarded<F>(
        &self,
        destination: &str,
        content: &str,
        options: TextSendOptions,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        self.send_text_guarded_impl(destination, content, options, before_submit)
            .await
    }

    /// Submit one text message with a final pre-submission guard invoked right
    /// before transport handoff. No automatic renewal or retry is performed.
    #[cfg(target_arch = "wasm32")]
    pub async fn send_text_guarded<F>(
        &self,
        destination: &str,
        content: &str,
        options: TextSendOptions,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + 'static,
    {
        self.send_text_guarded_impl(destination, content, options, before_submit)
            .await
    }

    pub(super) async fn send_text_guarded_impl<F>(
        &self,
        destination: &str,
        content: &str,
        options: TextSendOptions,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let destination_req = destination.to_owned();
        let destination_dec = destination.to_owned();
        let content = content.to_owned();
        let client_message_id = options.client_message_id;
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    522,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/newsendmsg"),
                    crate::wire::text_send_request_with_source(
                        &destination_req,
                        &content,
                        options.created_at,
                        options.client_message_id,
                        options.source.as_deref(),
                    )?,
                ))
            },
            move |_, reply| {
                crate::wire::decode_text_send(&reply, &destination_dec, client_message_id)
            },
            before_submit,
        )
        .await
    }

    /// Submit one "Pat" (拍一拍) request (`/cgi-bin/micromsg-bin/sendpat`, CGI 849).
    pub async fn send_pat_guarded<F>(
        &self,
        input: crate::pat::SendPatRequestInput,
        before_submit: F,
    ) -> Result<crate::pat::SendPatReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_pat_guarded_impl(input, before_submit).await
    }

    /// Compatibility spelling for callers of the iOS port.
    pub async fn send_typed_contact_card(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
    ) -> Result<crate::TextSendResult> {
        self.send_contact_card(
            destination,
            content,
            msg_type,
            created_at,
            client_message_id,
        )
        .await
    }

    /// Compatibility spelling; preserves the final submission guard.
    pub async fn send_typed_contact_card_guarded<F>(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_contact_card_guarded(
            destination,
            content,
            msg_type,
            created_at,
            client_message_id,
            before_submit,
        )
        .await
    }

    /// Submit one type-42 contact card message (`/cgi-bin/micromsg-bin/newsendmsg`, CGI 522).
    pub async fn send_contact_card_type42_guarded<F>(
        &self,
        destination: &str,
        card_xml: &str,
        options: TextSendOptions,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_contact_card_type42_guarded_impl(destination, card_xml, options, before_submit)
            .await
    }

    /// Execute one Red Packet (`receivewxhb`/`openwxhb`/`qrydetailwxhb`) or Transfer (`tenpay`) RPC.
    pub async fn payment_rpc_guarded<F>(
        &self,
        cgi: u16,
        path: &'static str,
        build: impl FnOnce(&AccountState) -> Result<Vec<u8>> + MaybeSend + 'static,
        before_submit: F,
    ) -> Result<crate::payments::PaymentJsonReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.payment_rpc_guarded_impl(cgi, path, build, before_submit)
            .await
    }

    pub(super) async fn send_pat_guarded_impl<F>(
        &self,
        input: crate::pat::SendPatRequestInput,
        before_submit: F,
    ) -> Result<crate::pat::SendPatReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    849,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendpat"),
                    crate::pat::send_pat_request(state, &input)?,
                ))
            },
            move |_, reply| crate::pat::decode_send_pat_response(&reply),
            before_submit,
        )
        .await
    }

    pub(super) async fn send_contact_card_type42_guarded_impl<F>(
        &self,
        destination: &str,
        card_xml: &str,
        options: TextSendOptions,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.send_contact_card_guarded_impl(
            destination,
            card_xml,
            42,
            options.created_at,
            options.client_message_id,
            before_submit,
        )
        .await
    }

    pub(super) async fn payment_rpc_guarded_impl<F>(
        &self,
        cgi: u16,
        path: &'static str,
        build: impl FnOnce(&AccountState) -> Result<Vec<u8>> + MaybeSend + 'static,
        before_submit: F,
    ) -> Result<crate::payments::PaymentJsonReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            move |state| Ok((cgi, Cow::Borrowed(path), build(state)?)),
            move |_, reply| {
                if cgi == 385 {
                    crate::payments::decode_tenpay_response(&reply)
                } else {
                    crate::payments::decode_hongbao_response(&reply)
                }
            },
            before_submit,
        )
        .await
    }

    /// Submit one contact-card message (`Type` 42, 66, or 67) over CGI `522`
    /// (`/cgi-bin/micromsg-bin/newsendmsg`). No automatic renewal or retry is performed.
    pub async fn send_contact_card(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
    ) -> Result<crate::TextSendResult> {
        self.send_contact_card_guarded(
            destination,
            content,
            msg_type,
            created_at,
            client_message_id,
            || Ok(()),
        )
        .await
    }

    /// Submit one contact-card message with a final pre-submission guard invoked
    /// right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn send_contact_card_guarded<F>(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        self.send_contact_card_guarded_impl(
            destination,
            content,
            msg_type,
            created_at,
            client_message_id,
            before_submit,
        )
        .await
    }

    /// Submit one contact-card message with a final pre-submission guard invoked
    /// right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(target_arch = "wasm32")]
    pub async fn send_contact_card_guarded<F>(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + 'static,
    {
        self.send_contact_card_guarded_impl(
            destination,
            content,
            msg_type,
            created_at,
            client_message_id,
            before_submit,
        )
        .await
    }

    pub(super) async fn send_contact_card_guarded_impl<F>(
        &self,
        destination: &str,
        content: &str,
        msg_type: u32,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let destination_req = destination.to_owned();
        let destination_dec = destination.to_owned();
        let content = content.to_owned();
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    522,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/newsendmsg"),
                    crate::wire::typed_contact_card_send_request(
                        &destination_req,
                        &content,
                        msg_type,
                        created_at,
                        client_message_id,
                    )?,
                ))
            },
            move |_, reply| {
                crate::wire::decode_text_send(&reply, &destination_dec, client_message_id)
            },
            before_submit,
        )
        .await
    }

    /// Submit one static location message (`Type` 48) over CGI `522`
    /// (`/cgi-bin/micromsg-bin/newsendmsg`). No automatic renewal or retry is performed.
    pub async fn send_location(
        &self,
        destination: &str,
        content_xml: &str,
        created_at: u32,
        client_message_id: u32,
    ) -> Result<crate::TextSendResult> {
        self.send_location_guarded(
            destination,
            content_xml,
            created_at,
            client_message_id,
            || Ok(()),
        )
        .await
    }

    /// Submit one static location message (`Type` 48) with a final pre-submission guard
    /// invoked right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn send_location_guarded<F>(
        &self,
        destination: &str,
        content_xml: &str,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        self.send_location_guarded_impl(
            destination,
            content_xml,
            created_at,
            client_message_id,
            before_submit,
        )
        .await
    }

    /// Submit one static location message (`Type` 48) with a final pre-submission guard
    /// invoked right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(target_arch = "wasm32")]
    pub async fn send_location_guarded<F>(
        &self,
        destination: &str,
        content_xml: &str,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + 'static,
    {
        self.send_location_guarded_impl(
            destination,
            content_xml,
            created_at,
            client_message_id,
            before_submit,
        )
        .await
    }

    pub(super) async fn send_location_guarded_impl<F>(
        &self,
        destination: &str,
        content_xml: &str,
        created_at: u32,
        client_message_id: u32,
        before_submit: F,
    ) -> Result<crate::TextSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let destination_req = destination.to_owned();
        let destination_dec = destination.to_owned();
        let content_xml = content_xml.to_owned();
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    522,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/newsendmsg"),
                    crate::forward::location_send_request(
                        &destination_req,
                        &content_xml,
                        created_at,
                        client_message_id,
                    )?,
                ))
            },
            move |_, reply| {
                crate::wire::decode_text_send(&reply, &destination_dec, client_message_id)
            },
            before_submit,
        )
        .await
    }

    /// Submit one type-`49` application message (such as a forwarded link, Channels card,
    /// or combine-and-forward `49/19` record) over CGI `222` (`/cgi-bin/micromsg-bin/sendappmsg`).
    /// No automatic renewal or retry is performed.
    pub async fn send_app_msg(
        &self,
        params: &crate::forward::AppMsgSendParams,
    ) -> Result<crate::media_send::MediaSendResult> {
        self.send_app_msg_guarded(params, || Ok(())).await
    }

    /// Submit one type-`49` application message over CGI `222` with a final pre-submission
    /// guard invoked right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn send_app_msg_guarded<F>(
        &self,
        params: &crate::forward::AppMsgSendParams,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        self.send_app_msg_guarded_impl(params, before_submit).await
    }

    /// Submit one type-`49` application message over CGI `222` with a final pre-submission
    /// guard invoked right before transport handoff. No automatic renewal or retry is performed.
    #[cfg(target_arch = "wasm32")]
    pub async fn send_app_msg_guarded<F>(
        &self,
        params: &crate::forward::AppMsgSendParams,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + 'static,
    {
        self.send_app_msg_guarded_impl(params, before_submit).await
    }

    pub(super) async fn send_app_msg_guarded_impl<F>(
        &self,
        params: &crate::forward::AppMsgSendParams,
        before_submit: F,
    ) -> Result<crate::media_send::MediaSendResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let req_params = params.clone();
        let client_id_dec = params.client_id.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    222,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendappmsg"),
                    crate::forward::app_msg_send_request(state, &req_params)?,
                ))
            },
            move |_, raw| crate::media_send::decode_file_send(&raw, &client_id_dec),
            before_submit,
        )
        .await
    }

    /// Execute one call request using this client's account. No automatic retry.
    pub async fn call_rpc(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
    ) -> Result<Vec<u8>> {
        self.call_rpc_guarded(route, request, || Ok(())).await
    }

    /// Recheck account lifetime and caller authority immediately before transport
    /// handoff. A returned error must not be interpreted as proof of no submission.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn call_rpc_guarded<F>(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        self.call_rpc_observed(route, request, before_submit, |_| Ok(()))
            .await
    }

    /// Recheck account lifetime and caller authority immediately before transport
    /// handoff. A returned error must not be interpreted as proof of no submission.
    #[cfg(target_arch = "wasm32")]
    pub async fn call_rpc_guarded<F>(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + 'static,
    {
        self.call_rpc_observed(route, request, before_submit, |_| Ok(()))
            .await
    }

    /// Retain a verified call reply before adopting its cookie or returning it to
    /// the calling runtime. The callback must protect these account-specific
    /// bytes, must not log them, and must not reenter this client. Failure is an
    /// uncertain submitted operation, not permission to submit another request.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn call_rpc_observed<F, O>(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        before_submit: F,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
        O: Fn(&[u8]) -> Result<()> + Send + Sync + 'static,
    {
        self.call_rpc_observed_impl(route, request, before_submit, retain_reply)
            .await
    }

    /// Retain a verified call reply before adopting its cookie or returning it to
    /// the calling runtime. The callback must protect these account-specific
    /// bytes, must not log them, and must not reenter this client. Failure is an
    /// uncertain submitted operation, not permission to submit another request.
    #[cfg(target_arch = "wasm32")]
    pub async fn call_rpc_observed<F, O>(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        before_submit: F,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + 'static,
        O: Fn(&[u8]) -> Result<()> + 'static,
    {
        self.call_rpc_observed_impl(route, request, before_submit, retain_reply)
            .await
    }

    pub(super) async fn call_rpc_observed_impl<F, O>(
        &self,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        before_submit: F,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
        O: Fn(&[u8]) -> Result<()> + MaybeSend + MaybeSync + 'static,
    {
        if let Some(transport) = self.transport.clone() {
            return self
                .call_rpc_async(
                    transport,
                    route,
                    request,
                    self.options.timeout,
                    before_submit,
                    retain_reply,
                    None::<std::future::Pending<()>>,
                )
                .await;
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            self.account_request(move |transport, state, check| {
                let mut transport = transport.clone();
                transport.call_reply_observer = Some(Arc::new(retain_reply));
                transport.call_rpc_snapshot_guarded(state, route, &request, || {
                    check()?;
                    before_submit()
                })
            })
            .await
        }
        #[cfg(target_arch = "wasm32")]
        {
            let _ = (route, request, before_submit, retain_reply);
            anyhow::bail!("Native client has no async transport configured")
        }
    }

    /// Poll call notifications with caller cancellation and account shutdown.
    /// Interruption is not proof that the read-only request was never submitted.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn call_live_sync_guarded<F, C>(
        &self,
        request: Vec<u8>,
        before_submit: F,
        cancellation: C,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
        C: Future<Output = ()> + Send + 'static,
    {
        self.call_live_sync_with_wait_timeout(
            request,
            self.options.timeout,
            before_submit,
            cancellation,
        )
        .await
    }

    /// Poll call notifications with caller cancellation and account shutdown.
    /// Interruption is not proof that the read-only request was never submitted.
    #[cfg(target_arch = "wasm32")]
    pub async fn call_live_sync_guarded<F, C>(
        &self,
        request: Vec<u8>,
        before_submit: F,
        cancellation: C,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + 'static,
        C: Future<Output = ()> + 'static,
    {
        self.call_live_sync_with_wait_timeout(
            request,
            self.options.timeout,
            before_submit,
            cancellation,
        )
        .await
    }

    /// Keep the handshake deadline independent of the long read-only wait.
    /// The caller owns any retry/reconciliation policy; this submits at most once.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn call_live_sync_with_wait_timeout<F, C>(
        &self,
        request: Vec<u8>,
        wait_timeout: Duration,
        before_submit: F,
        cancellation: C,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
        C: Future<Output = ()> + Send + 'static,
    {
        self.call_live_sync_observed(request, wait_timeout, before_submit, cancellation, |_| {
            Ok(())
        })
        .await
    }

    /// Keep the handshake deadline independent of the long read-only wait.
    /// The caller owns any retry/reconciliation policy; this submits at most once.
    #[cfg(target_arch = "wasm32")]
    pub async fn call_live_sync_with_wait_timeout<F, C>(
        &self,
        request: Vec<u8>,
        wait_timeout: Duration,
        before_submit: F,
        cancellation: C,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + 'static,
        C: Future<Output = ()> + 'static,
    {
        self.call_live_sync_observed(request, wait_timeout, before_submit, cancellation, |_| {
            Ok(())
        })
        .await
    }

    /// Poll call notifications with independent wait timeout, cancellation, and
    /// a reply-retention observer invoked before adopting any updated cookie.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn call_live_sync_observed<F, C, O>(
        &self,
        request: Vec<u8>,
        wait_timeout: Duration,
        before_submit: F,
        cancellation: C,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
        C: Future<Output = ()> + Send + 'static,
        O: Fn(&[u8]) -> Result<()> + Send + Sync + 'static,
    {
        self.call_live_sync_observed_impl(
            request,
            wait_timeout,
            before_submit,
            cancellation,
            retain_reply,
        )
        .await
    }

    /// Poll call notifications with independent wait timeout, cancellation, and
    /// a reply-retention observer invoked before adopting any updated cookie.
    #[cfg(target_arch = "wasm32")]
    pub async fn call_live_sync_observed<F, C, O>(
        &self,
        request: Vec<u8>,
        wait_timeout: Duration,
        before_submit: F,
        cancellation: C,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + 'static,
        C: Future<Output = ()> + 'static,
        O: Fn(&[u8]) -> Result<()> + 'static,
    {
        self.call_live_sync_observed_impl(
            request,
            wait_timeout,
            before_submit,
            cancellation,
            retain_reply,
        )
        .await
    }

    pub(super) async fn call_live_sync_observed_impl<F, C, O>(
        &self,
        request: Vec<u8>,
        wait_timeout: Duration,
        before_submit: F,
        cancellation: C,
        retain_reply: O,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
        C: Future<Output = ()> + MaybeSend + 'static,
        O: Fn(&[u8]) -> Result<()> + MaybeSend + MaybeSync + 'static,
    {
        ensure!(
            !wait_timeout.is_zero() && wait_timeout <= Duration::from_secs(120),
            "Invalid call poll wait timeout"
        );
        if let Some(transport) = self.transport.clone() {
            return self
                .call_rpc_async(
                    transport,
                    crate::calls::host_policy::CallHostRoute::LiveSync,
                    request,
                    wait_timeout,
                    before_submit,
                    retain_reply,
                    Some(cancellation),
                )
                .await;
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            let runtime = tokio::runtime::Handle::current();
            let account = self.owned_account()?.clone();
            self.account_request(move |transport, state, check| {
                let mut transport = transport.clone();
                transport.call_reply_observer = Some(Arc::new(retain_reply));
                transport.call_live_sync_snapshot_with_wait_timeout(
                    state,
                    &request,
                    wait_timeout,
                    || {
                        check()?;
                        before_submit()
                    },
                    |reply| runtime.block_on(wait_for_poll(reply, cancellation, account.stopped())),
                )
            })
            .await
        }
        #[cfg(target_arch = "wasm32")]
        {
            let _ = (
                request,
                wait_timeout,
                before_submit,
                cancellation,
                retain_reply,
            );
            anyhow::bail!("Native client has no async transport configured")
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn call_rpc_async<F, O, C>(
        &self,
        transport: crate::transport::ProtocolTransport,
        route: crate::calls::host_policy::CallHostRoute,
        request: Vec<u8>,
        exchange_timeout: Duration,
        before_submit: F,
        retain_reply: O,
        cancellation: Option<C>,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
        O: Fn(&[u8]) -> Result<()> + MaybeSend + MaybeSync + 'static,
        C: Future<Output = ()> + MaybeSend + 'static,
    {
        use crate::calls::{
            host_policy::{selected_policy, CallHostPolicy},
            host_transport::{CallHostRpcError, CallHostStage},
        };
        let options = self.options.clone();
        let runner = transport.clone();
        self.run_account_exchange(&runner, move |mut parts| async move {
            let request = Zeroizing::new(request);
            let result = async {
                let state = &mut parts.state;
                crate::mmtls::validate_short_route(route.path())
                    .map_err(|error| CallHostRpcError::from_cause(CallHostStage::Route, &error))?;
                let policy = selected_policy(&state.auth_snapshot, route.command())
                    .map_err(|_| CallHostRpcError::new(CallHostStage::Route, "policy", None))?;
                if policy != CallHostPolicy::Ordinary {
                    return Err(CallHostRpcError::new(
                        CallHostStage::Route,
                        "ax_unsupported",
                        None,
                    )
                    .into());
                }
                let short = Self::async_call_short_session(
                    &options,
                    &transport,
                    &parts.owner.short_link,
                    &state.long_host,
                )
                .await
                .map_err(|error| CallHostRpcError::from_cause(CallHostStage::Handshake, &error))?;
                let packet =
                    crate::business::AuthenticatedPacket::prepare(state, route.command(), &request)
                        .map_err(|error| {
                            CallHostRpcError::from_cause(CallHostStage::Prepare, &error)
                        })?;
                if parts.cancellation.load(Ordering::Acquire) {
                    return Err(
                        anyhow::anyhow!("Account request cancelled before submission")
                            .context(NativeRequestNotSubmitted),
                    );
                }
                parts
                    .exchange
                    .check()
                    .map_err(|error| error.context(NativeRequestNotSubmitted))?;
                before_submit()?;
                parts.prior_admission = true;
                let exchange_future = crate::mmtls::short_exchange_async(
                    &short,
                    &state.short_host,
                    route.path(),
                    &packet.packet,
                    exchange_timeout,
                    &*transport.http,
                    &*transport.clock,
                );
                let reply = match cancellation {
                    Some(cancel) => {
                        wait_for_poll(exchange_future, cancel, parts.owner.stopped()).await
                    }
                    None => exchange_future.await,
                }
                .map_err(|error| {
                    if error.is::<crate::calls::host_transport::CallLiveSyncInterrupted>() {
                        error
                    } else {
                        parts.owner.short_link.invalidate();
                        CallHostRpcError::from_cause(CallHostStage::Exchange, &error).into()
                    }
                })?;
                let (plain, cookie) = crate::calls::host_transport::decode_verified_reply(
                    state,
                    route.command(),
                    &reply,
                )?;
                retain_reply(&plain)?;
                if !cookie.is_empty() {
                    state.cookie = cookie;
                }
                Ok(plain)
            }
            .await;
            (parts, result)
        })
        .await
    }
}

impl NativeClient {
    /// Send one verified original GIF using the same type-2 probe and
    /// continuations as the journaled native path. A failed or cancelled
    /// handoff is not retried on either link.
    pub async fn send_sticker_guarded<F>(
        &self,
        recipient: &str,
        client_id: &str,
        gif: &[u8],
        mut before_submit: F,
    ) -> Result<String>
    where
        F: FnMut() -> Result<()> + MaybeSend + 'static,
    {
        use crate::sticker_send::{
            decode_sticker_send_acknowledgement, sticker_send_request, StickerSendChunk,
        };
        let prepared = || -> Result<_> {
            ensure!(
                wechat_media::inspect_image(gif)?.content_type == "image/gif",
                "Expected an original GIF sticker"
            );
            let transport = self
                .transport
                .clone()
                .ok_or_else(|| anyhow::anyhow!("No async sticker transport"))?;
            let owner = self.owned_account()?.clone();
            let owned = owner.begin()?;
            Ok((transport, owner, owned))
        };
        let (transport, owner, (exchange, mut state)) =
            prepared().map_err(|e| e.context(NativeRequestNotSubmitted))?;
        let digest = hex::encode(crate::crypto::md5(gif));
        let gif = gif.to_vec();
        let options = self.options.clone();
        let (recipient, client_id) = (recipient.to_owned(), client_id.to_owned());
        run_detached_exchange(&transport.clone(), move |cancellation| async move {
            let mut admitted = false;
            let mut handoff = false;
            let result = async {
                let mut offset = 0;
                let mut probe = true;
                let mut known_id: Option<String> = None;
                // Allow short acknowledgements, but never an unbounded sequence.
                let budget = gif.len().div_ceil(crate::sticker_send::STICKER_SEND_CHUNK) * 2 + 2;
                for _ in 0..budget {
                    let chunk = StickerSendChunk {
                        id: &digest,
                        recipient: &recipient,
                        client_id: &client_id,
                        source: &gif,
                        offset,
                        probe,
                    };
                    let request = Zeroizing::new(sticker_send_request(&state, &chunk)?);
                    let raw = Self::async_authenticated_rpc_step(
                        &options,
                        &transport,
                        &owner.short_link,
                        &exchange,
                        &cancellation,
                        &mut state,
                        &mut admitted,
                        175,
                        "/cgi-bin/micromsg-bin/sendemoji",
                        &request,
                        || {
                            before_submit().map_err(|e| {
                                if handoff {
                                    e
                                } else {
                                    e.context(NativeRequestNotSubmitted)
                                }
                            })?;
                            handoff = true;
                            Ok(())
                        },
                    )
                    .await?;
                    let receipt = decode_sticker_send_acknowledgement(&raw, &chunk)?;
                    if let Some(ref confirmed) = receipt.server_id {
                        ensure!(
                            known_id.as_ref().is_none_or(|old| old == confirmed),
                            "Sticker server ID changed"
                        );
                        known_id = Some(confirmed.clone());
                    }
                    offset = receipt.next_offset;
                    probe = false;
                    if offset as usize == gif.len() {
                        return receipt
                            .server_id
                            .ok_or_else(|| anyhow::anyhow!("Missing final sticker server ID"));
                    }
                }
                anyhow::bail!("Sticker acknowledgement budget exhausted")
            }
            .await;
            finish_account_exchange(exchange, &state, result)
        })
        .await
    }

    /// Upload one direct custom-sticker chunk. Journal before submission and
    /// retain the receipt; failure does not authorize an automatic resend.
    pub async fn upload_sticker_chunk(
        &self,
        source: &[u8],
        offset: u32,
    ) -> Result<crate::sticker_upload::StickerUploadAcknowledgement> {
        self.upload_sticker_chunk_guarded(source, offset, || Ok(()))
            .await
    }

    /// Upload a prepared sticker chunk only while its journaled Saved
    /// operation still owns the account lease.
    pub async fn upload_sticker_chunk_guarded<F>(
        &self,
        source: &[u8],
        offset: u32,
        before_submit: F,
    ) -> Result<crate::sticker_upload::StickerUploadAcknowledgement>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let source_req = source.to_vec();
        let source_len = u32::try_from(source.len())?;
        let source_md5 = hex::encode(crate::crypto::md5(source));
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    703,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmemojiupload"),
                    crate::sticker_upload::sticker_upload_request(&source_req, offset)?,
                ))
            },
            move |_, reply| {
                crate::sticker_upload::decode_sticker_upload(
                    &reply,
                    offset,
                    source_len,
                    &source_md5,
                )
            },
            before_submit,
        )
        .await
    }
    /// Read one custom-list page. The caller checks advancing cursors, retains
    /// the receipt and reconciles official-profile state after a complete list.
    pub async fn custom_sticker_page(
        &self,
        index: u32,
        data: &[u8],
    ) -> Result<crate::custom_stickers::CustomStickerPage> {
        self.custom_sticker_page_guarded(index, data, || Ok(()))
            .await
    }

    /// Read one Saved page while a caller still owns the same account lease.
    pub async fn custom_sticker_page_guarded<F>(
        &self,
        index: u32,
        data: &[u8],
        before_submit: F,
    ) -> Result<crate::custom_stickers::CustomStickerPage>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let request = crate::custom_stickers::custom_sticker_list_request(index, data)?;
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    697,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmbatchemojidownload"),
                    request,
                ))
            },
            |_, raw| crate::custom_stickers::decode_custom_stickers(&raw),
            before_submit,
        )
        .await
    }
    /// Read transport metadata for known custom sticker identities.
    pub async fn custom_sticker_metadata(
        &self,
        ids: &[String],
    ) -> Result<crate::custom_stickers::CustomStickerPage> {
        let request = crate::custom_stickers::custom_sticker_metadata_request(ids)?;
        self.account_single_rpc(
            move |_| {
                Ok((
                    697,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmbatchemojidownload"),
                    request,
                ))
            },
            |_, raw| crate::custom_stickers::decode_custom_stickers(&raw),
        )
        .await
    }
    /// Submit one journaled Saved mutation and return the original response even
    /// on service rejection. Retain it before decoding and then refresh the list.
    /// A transport error after submission leaves an uncertain outcome.
    pub async fn mutate_custom_sticker(
        &self,
        id: &str,
        action: &crate::custom_stickers::CustomStickerMutation,
    ) -> Result<Vec<u8>> {
        self.mutate_custom_sticker_guarded(id, action, || Ok(()))
            .await
    }

    /// Saved mutation with authorization revalidated immediately before handoff.
    pub async fn mutate_custom_sticker_guarded<F>(
        &self,
        id: &str,
        action: &crate::custom_stickers::CustomStickerMutation,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let request = crate::custom_stickers::custom_sticker_mutation_request(id, action)?;
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    698,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmbackupemojioperate"),
                    request,
                ))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }
}

impl NativeClient {
    /// Submit one direct custom-sticker upload chunk and return its raw
    /// acknowledgement for retention before validation. Journal each attempted
    /// offset; an error after submission has an uncertain outcome.
    pub async fn upload_sticker_chunk_raw(&self, source: &[u8], offset: u32) -> Result<Vec<u8>> {
        let request = crate::sticker_upload::sticker_upload_request(source, offset)?;
        self.account_single_rpc(
            move |_| {
                Ok((
                    703,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmemojiupload"),
                    request,
                ))
            },
            |_, raw| Ok(raw),
        )
        .await
    }
    /// Return one custom-list or metadata reply for caller-owned receipt
    /// retention. The request must come from the bounded custom-sticker builders.
    pub async fn custom_stickers_raw(&self, request: &[u8]) -> Result<Vec<u8>> {
        ensure!(request.len() <= 65536, "sticker_request_limit");
        let request = request.to_vec();
        self.account_single_rpc(
            move |_| {
                Ok((
                    697,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/mmbatchemojidownload"),
                    request,
                ))
            },
            |_, raw| Ok(raw),
        )
        .await
    }
    /// Submit one journaled probe or byte continuation for a single sticker
    /// send on the short link. Retain the raw reply before validating it.
    pub async fn send_sticker_chunk_raw(
        &self,
        chunk: &crate::sticker_send::StickerSendChunk<'_>,
    ) -> Result<Vec<u8>> {
        let (id, recipient, client_id) = (
            chunk.id.to_owned(),
            chunk.recipient.to_owned(),
            chunk.client_id.to_owned(),
        );
        let source = Zeroizing::new(chunk.source.to_vec());
        let (offset, probe) = (chunk.offset, chunk.probe);
        self.account_single_rpc(
            move |state| {
                let chunk = crate::sticker_send::StickerSendChunk {
                    id: &id,
                    recipient: &recipient,
                    client_id: &client_id,
                    source: &source,
                    offset,
                    probe,
                };
                Ok((
                    175,
                    Cow::Borrowed("/cgi-bin/micromsg-bin/sendemoji"),
                    crate::sticker_send::sticker_send_request(state, &chunk)?,
                ))
            },
            |_, raw| Ok(raw),
        )
        .await
    }
    /// Read a native pack-list page and return the raw reply for durable
    /// caller-owned receipt storage.
    pub async fn sticker_pack_page_raw(
        &self,
        feed: crate::sticker_packs::StickerPackFeed,
        cursor: &[u8],
    ) -> Result<Vec<u8>> {
        let cursor = cursor.to_vec();
        self.sticker_pack_raw(411, move |state| {
            crate::sticker_packs::sticker_pack_list_request(state, feed, &cursor)
        })
        .await
    }
    /// Read full metadata and content references for one product without
    /// acquiring media, as raw reply bytes.
    pub async fn sticker_pack_detail_raw(&self, id: &str) -> Result<Vec<u8>> {
        let id = id.to_owned();
        self.sticker_pack_raw(412, move |state| {
            crate::sticker_packs::sticker_pack_detail_request(state, &id)
        })
        .await
    }
    /// Read localized caption rows for one product, retaining the complete
    /// reply.
    pub async fn sticker_pack_captions_raw(&self, id: &str) -> Result<Vec<u8>> {
        let id = id.to_owned();
        self.sticker_pack_raw(521, move |state| {
            crate::sticker_packs::sticker_pack_captions_request(state, &id)
        })
        .await
    }
    /// Acquire one archive locator without changing pack membership. Journal
    /// the attempt before calling and retain the raw reply before decoding it.
    pub async fn sticker_pack_acquisition_raw(&self, id: &str) -> Result<Vec<u8>> {
        let id = id.to_owned();
        self.sticker_pack_raw(423, move |state| {
            crate::sticker_packs::sticker_pack_acquisition_request(state, &id)
        })
        .await
    }
    async fn sticker_pack_raw(
        &self,
        cgi: u16,
        build: impl FnOnce(&AccountState) -> Result<Vec<u8>> + MaybeSend + 'static,
    ) -> Result<Vec<u8>> {
        self.account_single_rpc(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(cgi)?;
                Ok((cgi, Cow::Borrowed(path), build(state)?))
            },
            |_, raw| Ok(raw),
        )
        .await
    }
}

impl NativeClient {
    /// Read one public or account-added feed page. Check advancing cursors and
    /// consume the complete added feed before replacing membership in a profile.
    pub async fn sticker_pack_page(
        &self,
        feed: crate::sticker_packs::StickerPackFeed,
        cursor: &[u8],
    ) -> Result<crate::sticker_packs::StickerPackPage> {
        let cursor = cursor.to_vec();
        self.account_single_rpc(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(411)?;
                let request =
                    crate::sticker_packs::sticker_pack_list_request(state, feed, &cursor)?;
                Ok((411, Cow::Borrowed(path), request))
            },
            |_, raw| crate::sticker_packs::decode_sticker_pack_page(&raw),
        )
        .await
    }
    /// Read product details and content references without adding or downloading it.
    pub async fn sticker_pack_detail(
        &self,
        id: &str,
    ) -> Result<crate::sticker_packs::StickerPackDetail> {
        let id_req = id.to_owned();
        let id_dec = id.to_owned();
        self.account_single_rpc(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(412)?;
                let request = crate::sticker_packs::sticker_pack_detail_request(state, &id_req)?;
                Ok((412, Cow::Borrowed(path), request))
            },
            move |_, raw| crate::sticker_packs::decode_sticker_pack_detail(&raw, &id_dec),
        )
        .await
    }
    /// Read localized captions; their presence establishes neither membership nor entitlement.
    pub async fn sticker_pack_captions(
        &self,
        id: &str,
    ) -> Result<crate::sticker_packs::StickerPackCaptions> {
        let id = id.to_owned();
        self.account_single_rpc(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(521)?;
                let request = crate::sticker_packs::sticker_pack_captions_request(state, &id)?;
                Ok((521, Cow::Borrowed(path), request))
            },
            |_, raw| crate::sticker_packs::decode_sticker_pack_captions(&raw),
        )
        .await
    }
    /// Submit a single journaled eligible-free membership intent and retain the
    /// raw acknowledgement before interpreting acceptance. No automatic retry.
    pub async fn set_sticker_pack_membership_raw(&self, id: &str, added: bool) -> Result<Vec<u8>> {
        self.set_sticker_pack_membership_guarded(id, added, || Ok(()))
            .await
    }

    /// Apply one confirmed pack membership intent while the caller's lease is valid.
    pub async fn set_sticker_pack_membership_guarded<F>(
        &self,
        id: &str,
        added: bool,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let id = id.to_owned();
        self.account_single_rpc_guarded(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(413)?;
                let request =
                    crate::sticker_packs::sticker_pack_membership_request(state, &id, added)?;
                Ok((413, Cow::Borrowed(path), request))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }

    /// Activate one free eligible pack without downloading its archive. A
    /// caller must verify current eligibility and check its separate membership.
    pub async fn acquire_sticker_pack_guarded<F>(
        &self,
        id: &str,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let id = id.to_owned();
        self.account_single_rpc_guarded(
            move |state| {
                let path = crate::sticker_packs::sticker_pack_rpc_path(423)?;
                let request = crate::sticker_packs::sticker_pack_acquisition_request(state, &id)?;
                Ok((423, Cow::Borrowed(path), request))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }
}

impl NativeClient {
    /// Discover a contact without saving or requesting friendship.
    pub async fn search_contact(&self, query: &str) -> Result<crate::ContactSearchResult> {
        self.search_contact_guarded(query, || Ok(())).await
    }

    /// Apply the caller's account-lease check immediately before handing off this request.
    pub async fn search_contact_guarded<F>(
        &self,
        query: &str,
        before_submit: F,
    ) -> Result<crate::ContactSearchResult>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let query_req = query.to_owned();
        let query_dec = query.to_owned();
        self.account_single_rpc_guarded(
            move |state| {
                let rpc = crate::contact_search_request(state, &query_req)?;
                super::super::contact_requests::validate_contact_rpc(&rpc)?;
                Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
            },
            move |_, raw| crate::decode_contact_search(&raw, &query_dec),
            before_submit,
        )
        .await
    }
    /// Submit one request; the embedding application owns journals and profile writeback.
    pub async fn send_contact_request(
        &self,
        input: &crate::SendContactRequest,
    ) -> Result<crate::ContactRequestReply> {
        self.send_contact_request_guarded(input, || Ok(())).await
    }

    /// Apply the caller's account-lease check immediately before handing off this request.
    pub async fn send_contact_request_guarded<F>(
        &self,
        input: &crate::SendContactRequest,
        before_submit: F,
    ) -> Result<crate::ContactRequestReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let input = input.clone();
        self.account_single_rpc_guarded(
            move |state| {
                let rpc = crate::send_contact_request_rpc(state, &input)?;
                super::super::contact_requests::validate_contact_rpc(&rpc)?;
                Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
            },
            |_, raw| crate::decode_contact_request(&raw),
            before_submit,
        )
        .await
    }
    /// Submit one acceptance with the exact received ticket.
    pub async fn accept_contact_request(
        &self,
        input: &crate::AcceptContactRequest,
    ) -> Result<crate::ContactRequestReply> {
        self.accept_contact_request_guarded(input, || Ok(())).await
    }

    /// Submit the acceptance only if the embedding caller's selected-account lease is still valid.
    pub async fn accept_contact_request_guarded<F>(
        &self,
        input: &crate::AcceptContactRequest,
        before_submit: F,
    ) -> Result<crate::ContactRequestReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let input = input.clone();
        self.account_single_rpc_guarded(
            move |state| {
                let rpc = crate::accept_contact_request_rpc(state, &input)?;
                super::super::contact_requests::validate_contact_rpc(&rpc)?;
                Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
            },
            |_, raw| crate::decode_contact_request(&raw),
            before_submit,
        )
        .await
    }
    /// Remove this account's relationship, preserving remote and local chat history.
    pub async fn remove_contact(&self, username: &str) -> Result<crate::GroupMutationReply> {
        self.remove_contact_guarded(username, || Ok(())).await
    }

    /// Submit the existing single-contact removal with an account-lease
    /// recheck before handoff. No retry and no history deletion are performed.
    pub async fn remove_contact_guarded<F>(
        &self,
        username: &str,
        before_submit: F,
    ) -> Result<crate::GroupMutationReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let rpc = crate::remove_contact_request(username)?;
        let group_rpc = crate::GroupRpc {
            cgi: rpc.cgi,
            path: rpc.path.clone(),
            opcode: Some(4),
            body: rpc.body.clone(),
        };
        self.account_single_rpc_guarded(
            move |_| {
                super::super::contact_requests::validate_contact_rpc(&rpc)?;
                Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
            },
            move |_, raw| crate::decode_group_mutation(&group_rpc, &raw, &[]),
            before_submit,
        )
        .await
    }
    /// Submit only the changed privacy masks, and validate the service's
    /// echoed recipient/mask/action for each result. No automatic retry.
    pub async fn update_contact_privacy_guarded<F>(
        &self,
        username: &str,
        before: crate::ContactPrivacySettings,
        after: crate::ContactPrivacySettings,
        before_submit: F,
    ) -> Result<crate::ContactPrivacyReply>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let user = username.to_owned();
        let reply_user = user.clone();
        self.account_single_rpc_guarded(
            move |state| {
                let rpc = crate::contact_privacy_request(state, &user, &before, &after)?;
                super::super::contact_requests::validate_contact_rpc(&rpc)?;
                Ok((rpc.cgi, Cow::Owned(rpc.path), rpc.body))
            },
            move |state, reply| {
                // The shared decoder correlates the echoed changes; the base
                // account fields are not part of the comparator.
                let rpc = crate::contact_privacy_request(state, &reply_user, &before, &after)?;
                crate::decode_contact_privacy_reply(&rpc, &reply)
            },
            before_submit,
        )
        .await
    }

    /// Return authenticated contact reply bytes for protected caller-owned receipt storage.
    pub async fn contact_rpc_raw(&self, request: &crate::ContactRpc) -> Result<Vec<u8>> {
        self.contact_rpc_raw_guarded(request, || Ok(())).await
    }

    /// Check the caller's authority immediately before the contact request is submitted.
    pub async fn contact_rpc_raw_guarded<F>(
        &self,
        request: &crate::ContactRpc,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let request = request.clone();
        self.account_single_rpc_guarded(
            move |_| {
                super::super::contact_requests::validate_contact_rpc(&request)?;
                Ok((request.cgi, Cow::Owned(request.path), request.body))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }

    /// Read one exact OpenIM contact using optional group context and a supplied ticket.
    pub async fn lookup_openim_contact(
        &self,
        username: &str,
        room: Option<&str>,
        ticket: Option<&str>,
    ) -> Result<crate::OpenImContact> {
        let raw = self
            .lookup_openim_contact_raw(username, room, ticket)
            .await?;
        crate::openim::decode_response(&raw, username)
    }

    /// Return the authenticated OpenIM reply bytes for caller-owned receipt storage and decoding.
    pub async fn lookup_openim_contact_raw(
        &self,
        username: &str,
        room: Option<&str>,
        ticket: Option<&str>,
    ) -> Result<Vec<u8>> {
        self.lookup_openim_contact_raw_guarded(username, room, ticket, || Ok(()))
            .await
    }

    /// Return an authenticated OpenIM reply after checking the caller's read scope.
    pub async fn lookup_openim_contact_raw_guarded<F>(
        &self,
        username: &str,
        room: Option<&str>,
        ticket: Option<&str>,
        before_submit: F,
    ) -> Result<Vec<u8>>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let mut request = Zeroizing::new(crate::openim::request(username, room, ticket)?);
        self.account_single_rpc_guarded(
            move |_| {
                Ok((
                    crate::openim::CGI,
                    Cow::Borrowed(crate::openim::PATH),
                    std::mem::take(&mut *request),
                ))
            },
            |_, raw| Ok(raw),
            before_submit,
        )
        .await
    }

    /// Request a new H5 ticket for Channels post lookups. Submitted once, without renewal or retry.
    pub async fn channels_ticket(&self) -> Result<crate::ChannelsTicket> {
        self.channels_ticket_guarded(|| Ok(())).await
    }

    /// Fetch a fresh ticket once, rechecking the caller's read scope before handoff.
    pub async fn channels_ticket_guarded<F>(
        &self,
        before_submit: F,
    ) -> Result<crate::ChannelsTicket>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        self.account_single_rpc_guarded(
            |state| {
                Ok((
                    super::super::channels::H5_AUTH_CGI,
                    Cow::Borrowed(super::super::channels::H5_AUTH_PATH),
                    super::super::channels::h5_auth_request(state)?,
                ))
            },
            |_, raw| super::super::channels::h5_auth_response(&Zeroizing::new(raw)),
            before_submit,
        )
        .await
    }

    /// Request the authenticated page address for a Channels post. Submitted once.
    pub async fn channels_page(&self, post: &crate::ChannelsPost) -> Result<crate::ChannelsPage> {
        self.channels_page_guarded(post, || Ok(())).await
    }

    /// Resolve the authenticated post page once, scoped to the caller's active read.
    pub async fn channels_page_guarded<F>(
        &self,
        post: &crate::ChannelsPost,
        before_submit: F,
    ) -> Result<crate::ChannelsPage>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let post = post.clone();
        self.account_single_rpc_guarded(
            move |state| {
                Ok((
                    super::super::channels::PAGE_CGI,
                    Cow::Borrowed(super::super::channels::PAGE_PATH),
                    super::super::channels::page_request(state, &post)?,
                ))
            },
            |_, raw| super::super::channels::page_response(&Zeroizing::new(raw)),
            before_submit,
        )
        .await
    }

    /// Request a Channels post's detail and return its single video's fresh playback material.
    /// Submitted once.
    pub async fn channels_media(
        &self,
        post: &crate::ChannelsPost,
        ticket: &crate::ChannelsTicket,
        page: &crate::ChannelsPage,
    ) -> Result<crate::ChannelsMedia> {
        self.channels_media_guarded(post, ticket, page, || Ok(()))
            .await
    }

    /// Resolve one video's playback material, with an immediate caller fence
    /// before the authenticated transfer request is handed off.
    pub async fn channels_media_guarded<F>(
        &self,
        post: &crate::ChannelsPost,
        ticket: &crate::ChannelsTicket,
        page: &crate::ChannelsPage,
        before_submit: F,
    ) -> Result<crate::ChannelsMedia>
    where
        F: FnOnce() -> Result<()> + MaybeSend + 'static,
    {
        let millis = if let Some(transport) = &self.transport {
            transport.clock.unix_time_ms()?
        } else {
            #[cfg(not(target_arch = "wasm32"))]
            {
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_err(|_| anyhow::anyhow!("channels_unsupported_media"))?
                    .as_millis() as u64
            }
            #[cfg(target_arch = "wasm32")]
            {
                anyhow::bail!("Native client has no async transport configured")
            }
        };
        let post_req = post.clone();
        let post_dec = post.clone();
        let ticket = ticket.clone();
        let page = page.clone_inner();
        self.account_single_rpc_guarded(
            move |state| {
                let json =
                    Zeroizing::new(super::super::channels::detail_json_at(&post_req, millis)?);
                let mut body =
                    super::super::channels::transfer_request(state, &ticket, &page, &json)?;
                Ok((
                    super::super::channels::TRANSFER_CGI,
                    Cow::Borrowed(super::super::channels::TRANSFER_PATH),
                    std::mem::take(&mut *body),
                ))
            },
            move |_, raw| {
                let reply = super::super::channels::transfer_response(&Zeroizing::new(raw))?;
                super::super::channels::parse_detail(&reply, &post_dec)
            },
            before_submit,
        )
        .await
    }
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;
    use crate::{
        calls::{
            host_policy::CallHostRoute,
            host_transport::{CallHostRpcError, CallHostStage, CallLiveSyncInterrupted},
        },
        mmtls::ShortSession,
        transport::{
            AsyncByteStream, Clock, HttpRequest, HttpResponse, HttpTransport, ProtocolTransport,
            StreamTransport, TransportError, TransportFuture,
        },
    };

    const HOST: &str = "long.weixin.qq.com";
    const PLAIN: &[u8] = b"synthetic call reply";
    const MINUTE_MS: u64 = 60_000;

    /// Counts handshake attempts. It cannot complete one: a fake cannot mint
    /// tickets signed by the production server pin.
    #[derive(Default)]
    struct TestStreams(AtomicU64);

    impl StreamTransport for TestStreams {
        fn connect<'a>(
            &'a self,
            host: &'a str,
            port: u16,
            _: Duration,
        ) -> TransportFuture<'a, Result<Box<dyn AsyncByteStream>>> {
            assert_eq!((host, port), (HOST, 80));
            self.0.fetch_add(1, Ordering::Relaxed);
            Box::pin(async { Err(TransportError::Disconnected.into()) })
        }
    }

    struct TestClock {
        monotonic: AtomicU64,
        unix: AtomicU64,
    }

    impl Clock for TestClock {
        fn monotonic_ms(&self) -> u64 {
            self.monotonic.load(Ordering::Relaxed)
        }

        fn unix_time_ms(&self) -> Result<u64> {
            Ok(self.unix.load(Ordering::Relaxed))
        }
    }

    #[derive(Clone, Copy)]
    enum Answer {
        Reply,
        /// The connection drops after the request was sent.
        Dropped,
        Timeout,
        /// The server refuses the request, as it would a ticket it rejects.
        Status(u16),
        /// The server answers with something the ticket does not authenticate.
        Garbage,
        /// The request is sent and no answer arrives.
        Never,
    }

    struct TestHttp {
        session: ShortSession,
        reply: Vec<u8>,
        answer: Mutex<Answer>,
        sent: tokio::sync::Notify,
        paths: Mutex<Vec<String>>,
    }

    impl HttpTransport for TestHttp {
        fn send(&self, request: HttpRequest) -> TransportFuture<'_, Result<HttpResponse>> {
            Box::pin(async move {
                let (path, host, _, body) = crate::mmtls::tests::handle_mock_short_exchange(
                    &self.session,
                    &request.body,
                    &self.reply,
                )?;
                assert_eq!(host, "short.weixin.qq.com");
                self.paths.lock().unwrap().push(path);
                self.sent.notify_one();
                let answer = *self.answer.lock().unwrap();
                let (status, body) = match answer {
                    Answer::Reply => (200, body),
                    Answer::Dropped => return Err(TransportError::Disconnected.into()),
                    Answer::Timeout => return Err(TransportError::Timeout.into()),
                    Answer::Status(status) => (status, vec![]),
                    Answer::Garbage => (200, vec![0x15; 64]),
                    Answer::Never => std::future::pending().await,
                };
                Ok(HttpResponse {
                    status,
                    headers: vec![],
                    body,
                })
            })
        }
    }

    struct Fixture {
        client: NativeClient,
        streams: Arc<TestStreams>,
        http: Arc<TestHttp>,
        clock: Arc<TestClock>,
    }

    impl Fixture {
        /// A client whose account holds a ticket issued now.
        fn new() -> Self {
            let mut state = super::super::tests::client()
                .export_account_state()
                .unwrap();
            // Accepted synthetic auth snapshot: BaseResponse ret=0, update mask=0.
            state.auth_snapshot.response = vec![10, 2, 8, 0, 16, 0];
            let reply = super::super::tests::call_reply(&state);
            let session = super::super::tests::synthetic_short_session();
            let streams = Arc::new(TestStreams::default());
            let http = Arc::new(TestHttp {
                session: session.clone(),
                reply,
                answer: Mutex::new(Answer::Reply),
                sent: tokio::sync::Notify::new(),
                paths: Mutex::default(),
            });
            let clock = Arc::new(TestClock {
                monotonic: AtomicU64::new(100),
                unix: AtomicU64::new(1_700_000_000_000),
            });
            let client = NativeClient::from_account_with_transport(
                state,
                NativeOptions::default(),
                ProtocolTransport::new(streams.clone(), http.clone(), clock.clone()),
            )
            .unwrap();
            client
                .owned_account()
                .unwrap()
                .short_link
                .put_issued(HOST, session, &*clock);
            Self {
                client,
                streams,
                http,
                clock,
            }
        }

        async fn rpc(&self) -> Result<Vec<u8>> {
            self.client
                .call_rpc(CallHostRoute::AppAuth, vec![8, 0])
                .await
        }

        fn answer(&self, answer: Answer) {
            *self.http.answer.lock().unwrap() = answer;
        }

        fn advance(&self, monotonic_ms: u64, unix_ms: u64) {
            self.clock
                .monotonic
                .fetch_add(monotonic_ms, Ordering::Relaxed);
            self.clock.unix.fetch_add(unix_ms, Ordering::Relaxed);
        }

        fn handshakes(&self) -> u64 {
            self.streams.0.load(Ordering::Relaxed)
        }

        fn submitted(&self) -> usize {
            self.http.paths.lock().unwrap().len()
        }
    }

    fn stage(error: &anyhow::Error) -> CallHostStage {
        error.downcast_ref::<CallHostRpcError>().unwrap().stage
    }

    #[tokio::test]
    async fn call_rpc_reuses_the_ticket_and_drops_it_after_a_failed_exchange_without_retry() {
        for failure in [
            Answer::Timeout,
            Answer::Dropped,
            Answer::Status(500),
            Answer::Garbage,
        ] {
            let call = Fixture::new();
            assert_eq!(call.rpc().await.unwrap(), PLAIN);
            assert_eq!(call.rpc().await.unwrap(), PLAIN);
            assert_eq!((call.handshakes(), call.submitted()), (0, 2));
            call.answer(failure);
            let error = call.rpc().await.unwrap_err();
            assert_eq!(stage(&error), CallHostStage::Exchange);
            // An uncertain request is not sent again, with or without a new ticket.
            assert_eq!((call.handshakes(), call.submitted()), (0, 3));
            call.answer(Answer::Reply);
            let error = call.rpc().await.unwrap_err();
            assert_eq!(stage(&error), CallHostStage::Handshake);
            assert_eq!((call.handshakes(), call.submitted()), (1, 3));
        }
    }

    #[tokio::test]
    async fn an_interrupted_call_poll_keeps_the_ticket_for_the_next_request() {
        let call = Fixture::new();
        call.answer(Answer::Never);
        let http = call.http.clone();
        let error = call
            .client
            .call_live_sync_observed(
                vec![8, 0],
                Duration::from_secs(1),
                || Ok(()),
                // Interrupt the poll once its request is on the wire.
                async move { http.sent.notified().await },
                |_| Ok(()),
            )
            .await
            .unwrap_err();
        assert!(error.is::<CallLiveSyncInterrupted>());
        assert_eq!(
            *call.http.paths.lock().unwrap(),
            [CallHostRoute::LiveSync.path()]
        );
        call.answer(Answer::Reply);
        assert_eq!(call.rpc().await.unwrap(), PLAIN);
        assert_eq!((call.handshakes(), call.submitted()), (0, 2));
    }

    #[tokio::test]
    async fn call_rpc_handshakes_before_sending_with_a_ticket_15_minutes_old_on_either_clock() {
        let call = Fixture::new();
        call.advance(14 * MINUTE_MS, 14 * MINUTE_MS);
        assert_eq!(call.rpc().await.unwrap(), PLAIN);
        assert_eq!((call.handshakes(), call.submitted()), (0, 1));
        // Both clocks, a host that slept, and a wall clock that did not move.
        for (monotonic, unix) in [(15, 15), (1, 15), (15, 1)] {
            let call = Fixture::new();
            call.advance(monotonic * MINUTE_MS, unix * MINUTE_MS);
            let error = call.rpc().await.unwrap_err();
            assert_eq!(stage(&error), CallHostStage::Handshake);
            assert_eq!((call.handshakes(), call.submitted()), (1, 0));
        }
    }
}
