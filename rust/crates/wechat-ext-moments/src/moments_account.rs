//! Guarded Moments RPC client backed by [`wechat_ext_rpc::ExtensionRpcSession`].

use crate::cdn_config::{decode_sns_normal_cdn_config, SnsNormalCdnRoute};
use crate::{
    self as moments, MomentAction, MomentPost, MomentPostIntent, MomentReplyTarget, MomentsPage,
    MomentsSyncBatch, MomentsSyncWireMode, MomentsUserPage, SnsUploadReceipt, SnsUploadRequest,
    TimelineCursor, UserPageCursor,
};
use anyhow::Result;
use std::borrow::Cow;
use wechat_ext_rpc::ExtensionRpcSession;
use wechat_protocol::media::CdnConfig;
use wechat_protocol::{protobuf as p, wire};

pub struct MomentsRpcClient<'a> {
    rpc: &'a ExtensionRpcSession,
}

impl<'a> MomentsRpcClient<'a> {
    pub fn new(rpc: &'a ExtensionRpcSession) -> Self {
        Self { rpc }
    }

    pub async fn moments_sync_guarded<F>(
        &self,
        key: Vec<u8>,
        before_submit: F,
    ) -> Result<MomentsSyncBatch>
    where
        F: FnOnce() -> Result<()>,
    {
        self.moments_sync_with_mode_guarded(
            key,
            MomentsSyncWireMode::StandardEmptyKey,
            before_submit,
        )
        .await
    }

    pub async fn moments_sync_with_mode_guarded<F>(
        &self,
        key: Vec<u8>,
        mode: MomentsSyncWireMode,
        before_submit: F,
    ) -> Result<MomentsSyncBatch>
    where
        F: FnOnce() -> Result<()>,
    {
        let prior = key.clone();
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        214,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnssync"),
                        moments::moments_sync_request_with_mode(state, &key, mode)?,
                    ))
                },
                move |_, reply| moments::decode_moments_sync(reply, &prior),
                before_submit,
            )
            .await
    }

    pub async fn moments_timeline_guarded<F>(
        &self,
        cursor: TimelineCursor,
        ad_json: String,
        before_submit: F,
    ) -> Result<MomentsPage>
    where
        F: FnOnce() -> Result<()>,
    {
        let prior = cursor.clone();
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        211,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnstimeline"),
                        moments::timeline_request(state, &cursor, &ad_json)?,
                    ))
                },
                move |state, reply| moments::decode_timeline(reply, &prior, &state.own_username),
                before_submit,
            )
            .await
    }

    pub async fn moments_user_page_guarded<F>(
        &self,
        username: String,
        cursor: UserPageCursor,
        before_submit: F,
    ) -> Result<MomentsUserPage>
    where
        F: FnOnce() -> Result<()>,
    {
        let prior = cursor.clone();
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        212,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnsuserpage"),
                        moments::user_page_request(state, &username, &cursor)?,
                    ))
                },
                move |state, reply| moments::decode_user_page(reply, &prior, &state.own_username),
                before_submit,
            )
            .await
    }

    pub async fn moments_detail_or_deleted_guarded<F>(
        &self,
        id: u64,
        before_submit: F,
    ) -> Result<Option<MomentPost>>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        210,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnsobjectdetail"),
                        moments::detail_request(state, id)?,
                    ))
                },
                move |state, reply| {
                    moments::decode_detail_or_deleted(reply, id, &state.own_username)
                },
                before_submit,
            )
            .await
    }

    pub async fn moments_detail_guarded<F>(&self, id: u64, before_submit: F) -> Result<MomentPost>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        210,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnsobjectdetail"),
                        moments::detail_request(state, id)?,
                    ))
                },
                move |state, reply| moments::decode_detail(reply, id, &state.own_username),
                before_submit,
            )
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn moments_action_guarded<F>(
        &self,
        id: u64,
        publisher: String,
        display: String,
        content: String,
        action_type: u32,
        created_at: u32,
        sequence: u64,
        before_submit: F,
    ) -> Result<MomentPost>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        213,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnscomment"),
                        moments::action_request(
                            state,
                            &MomentAction {
                                object_id: id,
                                publisher: &publisher,
                                own_display_name: &display,
                                content: &content,
                                action_type,
                                created_at,
                                sequence,
                                reply_to: None,
                            },
                        )?,
                    ))
                },
                move |state, reply| moments::decode_detail(reply, id, &state.own_username),
                before_submit,
            )
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn moments_reply_comment_guarded<F>(
        &self,
        id: u64,
        publisher: String,
        display: String,
        content: String,
        reply_username: String,
        reply_display_name: String,
        reply_comment_id: i32,
        created_at: u32,
        sequence: u64,
        before_submit: F,
    ) -> Result<MomentPost>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        213,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnscomment"),
                        moments::action_request(
                            state,
                            &MomentAction {
                                object_id: id,
                                publisher: &publisher,
                                own_display_name: &display,
                                content: &content,
                                action_type: 2,
                                created_at,
                                sequence,
                                reply_to: Some(MomentReplyTarget {
                                    username: &reply_username,
                                    display_name: &reply_display_name,
                                    comment_id: reply_comment_id,
                                }),
                            },
                        )?,
                    ))
                },
                move |state, reply| moments::decode_detail(reply, id, &state.own_username),
                before_submit,
            )
            .await
    }

    pub async fn moments_delete_own_post_guarded<F>(
        &self,
        selected: MomentPost,
        before_submit: F,
    ) -> Result<()>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        218,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnsobjectop"),
                        moments::delete_own_post_request(state, &selected)?,
                    ))
                },
                move |_, reply| moments::decode_operation(reply),
                before_submit,
            )
            .await
    }

    pub async fn moments_sns_cdn_config_guarded<F>(
        &self,
        route: SnsNormalCdnRoute,
        before_submit: F,
    ) -> Result<CdnConfig>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                |state| {
                    Ok((
                        379,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/getcdndns"),
                        p::bytes(1, &wire::base_request(&state.device, state.uin, 0)?),
                    ))
                },
                move |state, reply| decode_sns_normal_cdn_config(reply, state, route),
                before_submit,
            )
            .await
    }

    pub async fn moments_upload_media_guarded<F, G>(
        &self,
        route: SnsNormalCdnRoute,
        request: SnsUploadRequest,
        before_config: F,
        before_chunk: G,
    ) -> Result<SnsUploadReceipt>
    where
        F: FnOnce() -> Result<()>,
        G: FnMut(u64, u64) -> Result<()>,
    {
        let config = self
            .moments_sns_cdn_config_guarded(route, before_config)
            .await?;
        let transport = self.rpc.transport();
        moments::upload_sns_media_async(
            &config,
            &request,
            transport.streams.as_ref(),
            transport.clock.as_ref(),
            before_chunk,
        )
        .await
    }

    pub async fn moments_post_guarded<F>(
        &self,
        intent: MomentPostIntent,
        before_submit: F,
    ) -> Result<MomentPost>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        209,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnspost"),
                        moments::post_request(state, &intent)?,
                    ))
                },
                move |state, reply| moments::decode_post_response(reply, &state.own_username),
                before_submit,
            )
            .await
    }

    pub async fn moments_operation_guarded<F>(
        &self,
        id: u64,
        comment: Option<i32>,
        before_submit: F,
    ) -> Result<()>
    where
        F: FnOnce() -> Result<()>,
    {
        self.rpc
            .call_cgi_guarded(
                move |state| {
                    Ok((
                        218,
                        Cow::Borrowed("/cgi-bin/micromsg-bin/mmsnsobjectop"),
                        moments::operation_request(state, id, comment)?,
                    ))
                },
                move |_, reply| moments::decode_operation(reply),
                before_submit,
            )
            .await
    }
}
