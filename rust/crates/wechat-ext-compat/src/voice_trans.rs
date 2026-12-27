//! Voice-to-Text adapter backed by upstream `wechat_protocol::voice_trans`.

use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use std::time::Duration;
pub use wechat_protocol::voice_trans::{
    decode_check_voice_trans, decode_get_voice_trans_res, decode_upload_voice_for_trans,
    encode_check_voice_trans, encode_get_voice_trans_res, encode_upload_voice_for_trans,
    supported_voice_trans_audio, CheckVoiceReply, UploadVoiceTransReply, VoiceTransResult,
    VoiceTransScene, CHECK_VOICE_TRANS_CGI, CHECK_VOICE_TRANS_PATH, GET_VOICE_TRANS_RES_CGI,
    GET_VOICE_TRANS_RES_PATH, MAX_VOICE_TRANS_CHUNK_BYTES, UPLOAD_VOICE_FOR_TRANS_CGI,
    UPLOAD_VOICE_FOR_TRANS_PATH,
};
use wechat_protocol::NativeClient;

const MAX_POLL_ATTEMPTS: usize = 8;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceTranscriptResult {
    pub voice_id: String,
    pub text: String,
    pub completed: bool,
    pub status: i32,
}

#[derive(Debug, Clone)]
pub struct VoiceTransInput<'a> {
    pub voice_id: &'a str,
    pub msg_id: u32,
    pub new_msg_id: u64,
    pub from_user: &'a str,
    pub to_user: &'a str,
    pub scene: i32,
    pub sample_rate: i32,
    pub encoded_bytes: Option<&'a [u8]>,
}

/// Check, optionally upload SILK/AMR payload chunks, and poll for the transcript
/// using upstream `NativeClient` voice-transcription RPCs.
pub async fn transcribe_voice_with_client<F: Fn() -> Result<()>>(
    client: &NativeClient,
    input: VoiceTransInput<'_>,
    before_submit: F,
) -> Result<VoiceTranscriptResult> {
    let audio: Arc<[u8]> = input
        .encoded_bytes
        .filter(|b| !b.is_empty())
        .map(Arc::from)
        .ok_or_else(|| anyhow::anyhow!("Voice audio bytes unavailable for server transcription"))?;
    anyhow::ensure!(
        supported_voice_trans_audio(&audio),
        "Unsupported voice format for server transcription"
    );
    let scene = if input.scene == 2 {
        VoiceTransScene::Group
    } else {
        VoiceTransScene::Direct
    };
    let req = wechat_protocol::voice_trans::VoiceTransInput {
        voice_id: input.voice_id.to_owned(),
        msg_id: input.msg_id,
        new_msg_id: input.new_msg_id,
        from_user: input.from_user.to_owned(),
        to_user: input.to_user.to_owned(),
        scene,
        audio: audio.clone(),
    };

    before_submit()?;
    let check = client.check_voice_trans(&req).await?;
    if check.result.finished || !check.result.text.is_empty() {
        return Ok(VoiceTranscriptResult {
            voice_id: req.voice_id,
            text: check.result.text,
            completed: check.result.finished,
            status: 0,
        });
    }

    if let Some(upload) = check.upload {
        let mut pos = upload.start.min(audio.len() as u32) as usize;
        let mut chunk_len = if upload.chunk_len > 0 {
            (upload.chunk_len as usize).clamp(1, MAX_VOICE_TRANS_CHUNK_BYTES)
        } else {
            MAX_VOICE_TRANS_CHUNK_BYTES
        };
        while pos < audio.len() {
            let len = chunk_len.min(audio.len() - pos);
            before_submit()?;
            let reply = client
                .upload_voice_for_trans(&req, pos as u32, len as u32)
                .await?;
            match (reply.next_start_pos, reply.next_len) {
                (Some(0), Some(0)) => break,
                (Some(next_start), next_len)
                    if (next_start as usize) > pos && (next_start as usize) <= audio.len() =>
                {
                    pos = next_start as usize;
                    if let Some(n) = next_len.filter(|&v| v > 0) {
                        chunk_len = (n as usize).clamp(1, MAX_VOICE_TRANS_CHUNK_BYTES);
                    }
                }
                _ => pos += len,
            }
        }
    }

    let mut interval = check.poll_interval_secs;
    let mut latest = String::new();
    for attempt in 0..MAX_POLL_ATTEMPTS {
        let delay = match attempt {
            0 => Duration::from_millis(300),
            1 => Duration::from_millis(500),
            2 => Duration::from_millis(800),
            _ => Duration::from_secs(u64::from(interval.clamp(1, 2))),
        };
        tokio::time::sleep(delay).await;
        before_submit()?;
        let poll = client.get_voice_trans_result(&req.voice_id).await?;
        if !poll.result.text.is_empty() {
            latest = poll.result.text;
        }
        if poll.result.finished {
            return Ok(VoiceTranscriptResult {
                voice_id: req.voice_id,
                text: latest,
                completed: true,
                status: 0,
            });
        }
        interval = poll.poll_interval_secs;
    }

    Ok(VoiceTranscriptResult {
        voice_id: req.voice_id,
        text: latest,
        completed: false,
        status: 0,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::protobuf as p;

    #[test]
    fn delegates_voice_trans_codecs_to_upstream() {
        let state = crate::pb_helpers::test_account_state();
        let req = encode_check_voice_trans(
            &state,
            &wechat_protocol::voice_trans::VoiceTransInput {
                voice_id: "voice-123".to_owned(),
                msg_id: 7,
                new_msg_id: 999,
                from_user: "wxid_a".to_owned(),
                to_user: "wxid_b".to_owned(),
                scene: VoiceTransScene::Direct,
                audio: Arc::from(b"#!SILK_V3\x01\x02".as_slice()),
            },
        )
        .unwrap();
        assert!(!req.is_empty());
        assert!(supported_voice_trans_audio(b"#!SILK_V3\x01\x02"));
        assert!(supported_voice_trans_audio(b"#!AMR\n123"));

        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let trans_res =
            p::message(&[p::uint(1, 1), p::uint(2, 1), p::bytes(3, b"hello world")]).unwrap();
        let raw_resp =
            p::message(&[p::bytes(1, &base_ok), p::uint(2, 0), p::bytes(3, &trans_res)]).unwrap();
        let decoded = decode_check_voice_trans(&raw_resp).unwrap();
        assert_eq!(decoded.result.text, "hello world");
        assert!(decoded.result.finished);
    }
}
