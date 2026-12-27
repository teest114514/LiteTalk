//! WeChat LAN chat history migration receiver (phone -> LiteTalk iOS).
//! Implements CGI 595 `getconnectinfo` ticket management and the `GSMW` + RC4
//! + AES-128-ECB + `BakChatMsgList` recovery state machine.

use aes::cipher::{BlockDecrypt, KeyInit};
use aes::Aes128;
use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use wechat_ext_compat::ecosystem_ext::{ConnectInfoEndpoint, ResolvedConnectInfo};
use wechat_protocol::{protobuf as p, wire};
use zeroize::Zeroizing;

const GSMW_MAGIC: &[u8; 4] = b"GSMW";
const GSMW_HEADER_LEN: usize = 20;
const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;
const MAX_MSG_LIST_BYTES: usize = 16 * 1024 * 1024;
const MAX_QUEUED_MSG_LIST_TOTAL_BYTES: usize = 128 * 1024 * 1024;
const MAX_QUEUED_MSG_DATA_IDS: usize = 4_096;
const MAX_MEDIA_FILE_BYTES: usize = 64 * 1024 * 1024;
const WECHAT_IOS_CLIENT_VERSION: u64 = 0x1800_5130;

const PKT_AUTH_REQ: u16 = 1;
const PKT_AUTH_RESP: u16 = 2;
const PKT_START_REQ: u16 = 3;
const PKT_START_RESP: u16 = 4;
const PKT_CANCEL_REQ: u16 = 5;
const PKT_DATA_PUSH: u16 = 6;
const PKT_DATA_RESP: u16 = 7;
const PKT_FINISH_REQ: u16 = 8;
const PKT_HEARTBEAT_REQ: u16 = 9;
const PKT_HEARTBEAT_RESP: u16 = 10;
const PKT_REQUEST_SESSION: u16 = 11;
const PKT_REQUEST_SESSION_RESP: u16 = 12;
const PKT_SVR_ID_REQ: u16 = 13;
const PKT_SVR_ID_RESP: u16 = 14;
const PKT_DATA_TAG: u16 = 15;
const PKT_DATA_TAG_RESP: u16 = 16;
const PKT_COMMAND_REQ: u16 = 17;
const PKT_COMMAND_RESP: u16 = 18;
const PKT_FILTER_REQ: u16 = 19;
const PKT_FILTER_RESP: u16 = 20;

#[derive(Clone)]
pub(crate) struct MigrationTicket {
    pub id: String,
    pub key: Zeroizing<Vec<u8>>,
    pub hello: Zeroizing<String>,
    pub ok: Zeroizing<String>,
    pub endpoints: Vec<ConnectInfoEndpoint>,
    pub pc_name: String,
    pub pc_acct_name: String,
    pub wifi_name: String,
    pub estimated_bytes: u64,
    pub encry_flag: u32,
    pub own_account: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MigrationConnectInfo {
    pub ticket_id: String,
    pub session_id: String,
    pub source_device_name: String,
    pub source_account: String,
    pub own_account: String,
    pub account_matches: bool,
    pub wifi_name: String,
    pub estimated_bytes: u64,
    pub endpoints: Vec<String>,
    pub scene: u32,
    pub protocol_kind: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MigrationMediaImport {
    pub thread_id: String,
    pub server_or_local_id: String,
    pub media_type: u32,
    pub file_path: String,
}

struct MigrationRuntimeState {
    active: bool,
    phase: String,
    phase_label: String,
    received_bytes: u64,
    total_bytes: u64,
    total_sessions: u32,
    completed_sessions: u32,
    current_session_name: String,
    imported_messages: u64,
    imported_media_files: u64,
    speed_bytes_per_sec: u64,
    error_message: Option<String>,
    finished: bool,
    cancelled: bool,
    pending_messages: Vec<Value>,
    pending_session_titles: HashMap<String, String>,
    pending_media: Vec<MigrationMediaImport>,
    drained_message_keys: HashSet<(String, String)>,
}

impl Default for MigrationRuntimeState {
    fn default() -> Self {
        Self {
            active: false,
            phase: "idle".to_owned(),
            phase_label: "等待开始".to_owned(),
            received_bytes: 0,
            total_bytes: 0,
            total_sessions: 0,
            completed_sessions: 0,
            current_session_name: String::new(),
            imported_messages: 0,
            imported_media_files: 0,
            speed_bytes_per_sec: 0,
            error_message: None,
            finished: false,
            cancelled: false,
            pending_messages: Vec::new(),
            pending_session_titles: HashMap::new(),
            pending_media: Vec::new(),
            drained_message_keys: HashSet::new(),
        }
    }
}

fn cleanup_unconsumed_state(st: &mut MigrationRuntimeState) {
    for item in st.pending_media.drain(..) {
        let path = Path::new(&item.file_path);
        if path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with("imp_"))
        {
            let _ = std::fs::remove_file(path);
        }
    }
    st.pending_messages.clear();
    st.pending_session_titles.clear();
    st.drained_message_keys.clear();
}

pub(crate) struct MigrationCoordinator {
    tickets: Mutex<HashMap<String, MigrationTicket>>,
    active_server_id: Mutex<Option<String>>,
    state: Arc<Mutex<MigrationRuntimeState>>,
    cancel_flag: Mutex<Arc<AtomicBool>>,
    next_ticket_seq: Mutex<u64>,
}

impl Default for MigrationCoordinator {
    fn default() -> Self {
        Self {
            tickets: Mutex::new(HashMap::new()),
            active_server_id: Mutex::new(None),
            state: Arc::new(Mutex::new(MigrationRuntimeState::default())),
            cancel_flag: Mutex::new(Arc::new(AtomicBool::new(false))),
            next_ticket_seq: Mutex::new(1),
        }
    }
}

impl MigrationCoordinator {
    pub fn store_resolved(&self, resolved: ResolvedConnectInfo) -> MigrationConnectInfo {
        let mut seq = self.next_ticket_seq.lock().unwrap_or_else(|e| e.into_inner());
        let ticket_id = format!("mig-{}-{}", *seq, resolved.id.chars().take(8).collect::<String>());
        *seq += 1;
        drop(seq);

        let endpoints_display: Vec<String> = resolved
            .addrs
            .iter()
            .flat_map(|ep| ep.ports.iter().map(move |port| format!("{}:{port}", ep.ip)))
            .collect();
        let account_matches = resolved.pc_acct_name.is_empty()
            || resolved.pc_acct_name.eq_ignore_ascii_case(&resolved.own_account);

        let info = MigrationConnectInfo {
            ticket_id: ticket_id.clone(),
            session_id: resolved.id.clone(),
            source_device_name: if resolved.pc_name.is_empty() {
                "原手机微信".to_owned()
            } else {
                resolved.pc_name.clone()
            },
            source_account: resolved.pc_acct_name.clone(),
            own_account: resolved.own_account.clone(),
            account_matches,
            wifi_name: resolved.wifi_name.clone(),
            estimated_bytes: resolved.data_size,
            endpoints: endpoints_display,
            scene: resolved.scene,
            protocol_kind: "WeChat LAN Migration (GSMW)".to_owned(),
        };

        let ticket = MigrationTicket {
            id: resolved.id,
            key: resolved.key,
            hello: Zeroizing::new(resolved.hello),
            ok: Zeroizing::new(resolved.ok),
            endpoints: resolved.addrs,
            pc_name: resolved.pc_name,
            pc_acct_name: resolved.pc_acct_name,
            wifi_name: resolved.wifi_name,
            estimated_bytes: resolved.data_size,
            encry_flag: resolved.encry_flag,
            own_account: resolved.own_account,
        };

        let mut tickets = self.tickets.lock().unwrap_or_else(|e| e.into_inner());
        if tickets.len() >= 16 {
            tickets.clear();
        }
        tickets.insert(ticket_id, ticket);
        info
    }

    pub fn start_import(
        &self,
        runtime: &tokio::runtime::Handle,
        ticket_id: &str,
        staging_dir: PathBuf,
    ) -> Result<()> {
        let ticket = {
            let tickets = self.tickets.lock().unwrap_or_else(|e| e.into_inner());
            tickets
                .get(ticket_id)
                .cloned()
                .ok_or_else(|| anyhow!("迁移凭证已失效，请重新扫描二维码"))?
        };
        if !ticket.pc_acct_name.is_empty()
            && !ticket.pc_acct_name.eq_ignore_ascii_case(&ticket.own_account)
        {
            bail!(
                "二维码所属账号（{}）与当前登录账号（{}）不一致",
                ticket.pc_acct_name,
                ticket.own_account
            );
        }

        // Cancel any previous run.
        let new_cancel = Arc::new(AtomicBool::new(false));
        {
            let mut flag = self.cancel_flag.lock().unwrap_or_else(|e| e.into_inner());
            flag.store(true, Ordering::Release);
            *flag = new_cancel.clone();
        }
        *self
            .active_server_id
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            cleanup_unconsumed_state(&mut st);
            *st = MigrationRuntimeState {
                active: true,
                phase: "connecting".to_owned(),
                phase_label: "正在连接原手机局域网端口…".to_owned(),
                total_bytes: ticket.estimated_bytes,
                ..Default::default()
            };
        }

        let state_arc = self.state.clone();
        runtime.spawn(async move {
            if let Err(err) =
                run_migration_session(ticket, staging_dir, state_arc.clone(), new_cancel.clone())
                    .await
            {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                if !st.cancelled && !st.finished {
                    cleanup_unconsumed_state(&mut st);
                    st.active = false;
                    st.phase = "error".to_owned();
                    st.phase_label = "迁移中断".to_owned();
                    st.error_message = Some(err.to_string());
                }
            }
        });

        Ok(())
    }

    pub fn start_server_import(
        &self,
        runtime: &tokio::runtime::Handle,
        listener: tokio::net::TcpListener,
        ticket: MigrationTicket,
        staging_dir: PathBuf,
        phone_ip: &str,
        scene: u32,
    ) -> Result<MigrationConnectInfo> {
        let mut seq = self.next_ticket_seq.lock().unwrap_or_else(|e| e.into_inner());
        let ticket_id = format!("srv-{}-{}", *seq, ticket.id.chars().take(8).collect::<String>());
        *seq += 1;
        drop(seq);

        let new_cancel = Arc::new(AtomicBool::new(false));
        {
            let mut flag = self.cancel_flag.lock().unwrap_or_else(|e| e.into_inner());
            flag.store(true, Ordering::Release);
            *flag = new_cancel.clone();
        }
        *self
            .active_server_id
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(ticket.id.clone());

        let endpoints_display: Vec<String> = ticket
            .endpoints
            .iter()
            .flat_map(|ep| ep.ports.iter().map(move |port| format!("{}:{port}", ep.ip)))
            .collect();

        let info = MigrationConnectInfo {
            ticket_id,
            session_id: ticket.id.clone(),
            source_device_name: if phone_ip.trim().is_empty() {
                "手机微信".to_owned()
            } else {
                format!("手机微信 ({})", phone_ip.trim())
            },
            source_account: ticket.own_account.clone(),
            own_account: ticket.own_account.clone(),
            account_matches: true,
            wifi_name: ticket.wifi_name.clone(),
            estimated_bytes: 0,
            endpoints: endpoints_display,
            scene,
            protocol_kind: "WeChat LAN Export-to-PC (GSMW Server)".to_owned(),
        };

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            cleanup_unconsumed_state(&mut st);
            *st = MigrationRuntimeState {
                active: true,
                phase: "waiting_phone".to_owned(),
                phase_label: "已响应手机，等待手机建立局域网连接…".to_owned(),
                ..Default::default()
            };
        }

        let state_arc = self.state.clone();
        runtime.spawn(async move {
            if let Err(err) = run_migration_server_session(
                listener,
                ticket,
                staging_dir,
                state_arc.clone(),
                new_cancel.clone(),
            )
            .await
            {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                if !st.cancelled && !st.finished {
                    cleanup_unconsumed_state(&mut st);
                    st.active = false;
                    st.phase = "error".to_owned();
                    st.phase_label = "导出接收中断".to_owned();
                    st.error_message = Some(err.to_string());
                }
            }
        });

        Ok(info)
    }

    pub fn active_server_id(&self) -> Option<String> {
        self.active_server_id
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn poll_and_drain(&self) -> Value {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let drain_msgs_count = st.pending_messages.len().min(512);
        let drained_messages: Vec<Value> = st.pending_messages.drain(..drain_msgs_count).collect();
        for msg in &drained_messages {
            if let (Some(thread_id), Some(id)) = (
                msg.get("threadID").and_then(|v| v.as_str()),
                msg.get("id").and_then(|v| v.as_str()),
            ) {
                if !thread_id.is_empty() && !id.is_empty() {
                    st.drained_message_keys
                        .insert((thread_id.to_owned(), id.to_owned()));
                }
            }
        }
        let drained_titles = std::mem::take(&mut st.pending_session_titles);
        let force_flush_media = st.pending_messages.is_empty() && !st.active;
        let mut drained_media = Vec::new();
        let mut remaining_media = Vec::new();
        let pending_media = std::mem::take(&mut st.pending_media);
        for item in pending_media {
            let ready = force_flush_media
                || st
                    .drained_message_keys
                    .contains(&(item.thread_id.clone(), item.server_or_local_id.clone()));
            if ready && drained_media.len() < 128 {
                drained_media.push(item);
            } else {
                remaining_media.push(item);
            }
        }
        st.pending_media = remaining_media;
        let has_more_drained =
            !st.pending_messages.is_empty() || !st.pending_media.is_empty();
        let effective_active = st.active || has_more_drained;
        let phase = if !st.active && st.finished && has_more_drained {
            "committing"
        } else {
            st.phase.as_str()
        };
        let phase_label = if !st.active && st.finished && has_more_drained {
            "正在写入本地数据库…"
        } else {
            st.phase_label.as_str()
        };

        json!({
            "active": effective_active,
            "phase": phase,
            "phaseLabel": phase_label,
            "receivedBytes": st.received_bytes,
            "totalBytes": st.total_bytes,
            "totalSessions": st.total_sessions,
            "completedSessions": st.completed_sessions,
            "currentSessionName": st.current_session_name,
            "importedMessages": st.imported_messages,
            "importedMediaFiles": st.imported_media_files,
            "speedBytesPerSec": st.speed_bytes_per_sec,
            "errorMessage": st.error_message,
            "finished": st.finished && !has_more_drained,
            "cancelled": st.cancelled,
            "messages": drained_messages,
            "sessionTitles": drained_titles,
            "mediaImports": drained_media,
        })
    }

    pub fn cancel(&self) {
        let flag = self.cancel_flag.lock().unwrap_or_else(|e| e.into_inner());
        flag.store(true, Ordering::Release);
        *self
            .active_server_id
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        cleanup_unconsumed_state(&mut st);
        if st.active {
            st.active = false;
            st.cancelled = true;
            st.phase = "cancelled".to_owned();
            st.phase_label = "已停止导入".to_owned();
        }
    }
}

fn rc4_crypt(data: &[u8], key: &[u8]) -> Vec<u8> {
    if key.is_empty() || data.is_empty() {
        return data.to_vec();
    }
    let mut s = [0u8; 256];
    for (i, item) in s.iter_mut().enumerate() {
        *item = i as u8;
    }
    let mut j: usize = 0;
    for i in 0..256 {
        j = (j + usize::from(s[i]) + usize::from(key[i % key.len()])) & 0xff;
        s.swap(i, j);
    }
    let mut out = Vec::with_capacity(data.len());
    let mut i: usize = 0;
    let mut j2: usize = 0;
    for &b in data {
        i = (i + 1) & 0xff;
        j2 = (j2 + usize::from(s[i])) & 0xff;
        s.swap(i, j2);
        let k = s[(usize::from(s[i]) + usize::from(s[j2])) & 0xff];
        out.push(b ^ k);
    }
    out
}

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xffff_ffff;
    for &byte in data {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xedb8_8320 & mask);
        }
    }
    !crc
}

fn aes_128_ecb_decrypt(data: &[u8], key: &[u8], pkcs7_padding: bool) -> Option<Vec<u8>> {
    if key.len() < 16 || data.is_empty() || data.len() % 16 != 0 {
        return None;
    }
    let cipher = Aes128::new_from_slice(&key[..16]).ok()?;
    let mut buf = data.to_vec();
    for chunk in buf.chunks_exact_mut(16) {
        let block = aes::Block::from_mut_slice(chunk);
        cipher.decrypt_block(block);
    }
    if pkcs7_padding {
        let pad = *buf.last()? as usize;
        if pad == 0 || pad > 16 || pad > buf.len() {
            return None;
        }
        if !buf[buf.len() - pad..].iter().all(|&b| usize::from(b) == pad) {
            return None;
        }
        buf.truncate(buf.len() - pad);
    }
    Some(buf)
}

fn aes_128_ecb_decrypt_pkcs7(data: &[u8], key: &[u8]) -> Option<Vec<u8>> {
    aes_128_ecb_decrypt(data, key, true)
}

fn decrypt_data_push_chunk(
    chunk: &[u8],
    key: &[u8],
    encry_flag: u32,
    fragment_size: usize,
    is_final: bool,
    checksum: u32,
) -> Vec<u8> {
    let matches_spec = |buf: &[u8]| -> bool {
        let size_ok = fragment_size == 0
            || buf.len() == fragment_size
            || (buf.len() - (buf.len() & 0xf)) + 16 == fragment_size;
        let crc_ok = checksum == 0 || crc32_ieee(buf) == checksum;
        size_ok && crc_ok
    };
    let try_decrypt = |pad: bool| -> Option<Vec<u8>> { aes_128_ecb_decrypt(chunk, key, pad) };

    if encry_flag == 0 && matches_spec(chunk) {
        return chunk.to_vec();
    }
    if let Some(plain) = try_decrypt(is_final) {
        if matches_spec(&plain) {
            return plain;
        }
    }
    if matches_spec(chunk) {
        return chunk.to_vec();
    }
    if let Some(plain) = try_decrypt(!is_final) {
        if matches_spec(&plain) {
            return plain;
        }
    }
    if encry_flag != 0 {
        if let Some(plain) = try_decrypt(is_final) {
            return plain;
        }
    }
    chunk.to_vec()
}

fn encode_gsmw_frame(seq: u32, pkt_type: u16, body: &[u8], key: &[u8]) -> Result<Vec<u8>> {
    let payload = if pkt_type == PKT_AUTH_REQ || pkt_type == PKT_AUTH_RESP {
        body.to_vec()
    } else {
        rc4_crypt(body, key)
    };
    let total_len = u32::try_from(GSMW_HEADER_LEN + payload.len())
        .context("GSMW frame exceeds u32")?;
    let mut frame = Vec::with_capacity(GSMW_HEADER_LEN + payload.len());
    frame.extend_from_slice(GSMW_MAGIC);
    frame.extend_from_slice(&seq.to_be_bytes());
    frame.extend_from_slice(&1u16.to_be_bytes()); // version = 1
    frame.extend_from_slice(&pkt_type.to_be_bytes());
    frame.extend_from_slice(&total_len.to_be_bytes());
    frame.extend_from_slice(&0u32.to_be_bytes());
    frame.extend_from_slice(&payload);
    let crc = crc32_ieee(&frame);
    frame[16..20].copy_from_slice(&crc.to_be_bytes());
    Ok(frame)
}

fn encode_lan_cs_gsmw_frame(
    seq: u32,
    pkt_type: u16,
    body: &[u8],
    key: &[u8],
    framed: bool,
) -> Result<Vec<u8>> {
    let frame = encode_gsmw_frame(seq, pkt_type, body, key)?;
    if !framed {
        return Ok(frame);
    }
    let outer_len = u32::try_from(frame.len() + 4).context("mars::lan_cs frame exceeds u32")?;
    let mut out = Vec::with_capacity(4 + frame.len());
    out.extend_from_slice(&outer_len.to_be_bytes());
    out.extend_from_slice(&frame);
    Ok(out)
}

async fn read_gsmw_frame<R: tokio::io::AsyncRead + Unpin>(
    stream: &mut R,
    key: &[u8],
) -> Result<(u32, u16, Vec<u8>, bool)> {
    let mut first4 = [0u8; 4];
    stream.read_exact(&mut first4).await?;
    let mut header = [0u8; GSMW_HEADER_LEN];
    let (was_framed, outer_len) = if &first4 == GSMW_MAGIC {
        header[0..4].copy_from_slice(&first4);
        stream.read_exact(&mut header[4..GSMW_HEADER_LEN]).await?;
        (false, 0usize)
    } else {
        let outer = u32::from_be_bytes(first4) as usize;
        ensure!(
            (4 + GSMW_HEADER_LEN..=4 + MAX_FRAME_BYTES).contains(&outer),
            "迁移外层帧长度异常 ({outer})"
        );
        stream.read_exact(&mut header).await?;
        (true, outer)
    };
    ensure!(&header[0..4] == GSMW_MAGIC, "收到无效的局域网迁移帧头");
    let seq = u32::from_be_bytes([header[4], header[5], header[6], header[7]]);
    let version = u16::from_be_bytes([header[8], header[9]]);
    ensure!(version == 1, "不支持的迁移协议版本 ({version})");
    let pkt_type = u16::from_be_bytes([header[10], header[11]]);
    let total_len = u32::from_be_bytes([header[12], header[13], header[14], header[15]]) as usize;
    ensure!(
        (GSMW_HEADER_LEN..=MAX_FRAME_BYTES).contains(&total_len),
        "迁移帧长度异常 ({total_len})"
    );
    if was_framed {
        ensure!(
            total_len == outer_len - 4,
            "迁移帧长度不匹配 (outer={outer_len}, inner={total_len})"
        );
    }
    let expected_crc = u32::from_be_bytes([header[16], header[17], header[18], header[19]]);
    let payload_len = total_len - GSMW_HEADER_LEN;
    let mut payload = vec![0u8; payload_len];
    if payload_len > 0 {
        stream.read_exact(&mut payload).await?;
    }
    if expected_crc != 0 {
        let mut check = Vec::with_capacity(total_len);
        check.extend_from_slice(&header[0..16]);
        check.extend_from_slice(&0u32.to_be_bytes());
        check.extend_from_slice(&payload);
        let actual_crc = crc32_ieee(&check);
        ensure!(actual_crc == expected_crc, "迁移数据包校验失败 (CRC32)");
    }
    let plain = if pkt_type == PKT_AUTH_REQ || pkt_type == PKT_AUTH_RESP {
        payload
    } else {
        rc4_crypt(&payload, key)
    };
    Ok((seq, pkt_type, plain, was_framed))
}

async fn connect_best_endpoint(endpoints: &[ConnectInfoEndpoint]) -> Result<TcpStream> {
    let mut candidates: Vec<SocketAddr> = Vec::new();
    for ep in endpoints {
        for &port in &ep.ports {
            if let Ok(ip) = ep.ip.parse::<std::net::IpAddr>() {
                candidates.push(SocketAddr::new(ip, port));
            }
        }
    }
    // Prefer IPv4 first on iOS LAN.
    candidates.sort_by_key(|addr| if addr.is_ipv4() { 0 } else { 1 });
    ensure!(!candidates.is_empty(), "没有可用的局域网 IP 和端口");

    let mut last_err = None;
    for addr in candidates {
        match tokio::time::timeout(Duration::from_secs(6), TcpStream::connect(addr)).await {
            Ok(Ok(stream)) => {
                let _ = stream.set_nodelay(true);
                return Ok(stream);
            }
            Ok(Err(err)) => last_err = Some(err.to_string()),
            Err(_) => last_err = Some("连接超时".to_owned()),
        }
    }
    Err(anyhow!(
        "无法连接原手机局域网端口（请确认两台设备在同一 Wi-Fi 并已开启「本地网络」权限）：{}",
        last_err.unwrap_or_else(|| "未知错误".to_owned())
    ))
}

fn opt_bytes<'a>(fields: &'a [p::Field], number: u32) -> Option<&'a [u8]> {
    fields.iter().rev().find_map(|f| match (f.number == number, &f.value) {
        (true, p::Value::Bytes(b)) => Some(b.as_slice()),
        _ => None,
    })
}

fn opt_str(fields: &[p::Field], number: u32) -> Option<String> {
    opt_bytes(fields, number)
        .and_then(|b| std::str::from_utf8(b).ok())
        .map(str::to_owned)
}

fn opt_u64(fields: &[p::Field], number: u32) -> Option<u64> {
    fields.iter().rev().find_map(|f| match (f.number == number, &f.value) {
        (true, p::Value::Varint(v)) => Some(*v),
        _ => None,
    })
}

fn opt_i64(fields: &[p::Field], number: u32) -> Option<i64> {
    opt_u64(fields, number).map(|v| v as i64)
}

fn opt_i32(fields: &[p::Field], number: u32) -> Option<i32> {
    opt_u64(fields, number).map(|v| v as i32)
}

fn opt_u32(fields: &[p::Field], number: u32) -> Option<u32> {
    opt_u64(fields, number).map(|v| v as u32)
}

fn sk_str(fields: &[p::Field], number: u32) -> String {
    let Some(raw) = opt_bytes(fields, number) else {
        return String::new();
    };
    if let Ok(nested) = p::decode(raw) {
        if let Some(s) = opt_str(&nested, 1) {
            return s;
        }
    }
    String::from_utf8_lossy(raw).into_owned()
}

fn decode_packed_varints(mut bytes: &[u8]) -> Vec<u64> {
    let mut out = Vec::new();
    while !bytes.is_empty() {
        let mut val: u64 = 0;
        let mut shift = 0u32;
        let mut idx = 0usize;
        let mut done = false;
        while idx < bytes.len() && shift < 64 {
            let b = bytes[idx];
            idx += 1;
            val |= u64::from(b & 0x7f) << shift;
            if (b & 0x80) == 0 {
                done = true;
                break;
            }
            shift += 7;
        }
        if !done {
            break;
        }
        out.push(val);
        bytes = &bytes[idx..];
    }
    out
}

fn deterministic_new_msg_id(
    thread: &str,
    created_at: u32,
    msg_id: u32,
    client_msg_id: &str,
    index: usize,
) -> u64 {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(thread.as_bytes());
    hasher.update(b"|");
    hasher.update(created_at.to_le_bytes());
    hasher.update(msg_id.to_le_bytes());
    hasher.update(client_msg_id.as_bytes());
    hasher.update((index as u64).to_le_bytes());
    let digest = hasher.finalize();
    let raw = u64::from_le_bytes([
        digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
    ]);
    // Keep positive and non-zero.
    (raw & 0x7fff_ffff_ffff_ffff).max(1)
}

fn sanitize_staging_filename(data_id: &str) -> String {
    let clean: String = data_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .take(96)
        .collect();
    if clean.is_empty() {
        "media_blob".to_owned()
    } else {
        clean
    }
}

struct ConvertedBatch {
    commands: Vec<wire::SyncCommand>,
    media_links: Vec<(String, String, u32, u32, String)>, // (thread_id, server_id, msg_type, media_type, media_id)
    inline_media: Vec<MigrationMediaImport>,
}

struct StagingCleanupGuard(Vec<PathBuf>);

impl Drop for StagingCleanupGuard {
    fn drop(&mut self) {
        for path in self.0.drain(..) {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn stage_voice_media(
    raw: &[u8],
    staging_dir: &Path,
    media_export_seq: &mut u64,
    thread_id: &str,
    server_id: &str,
    out: &mut Vec<MigrationMediaImport>,
) {
    if raw.is_empty() {
        return;
    }
    if let Some(wav) = crate::voices::to_wav(raw) {
        *media_export_seq += 1;
        let wav_path = staging_dir.join(format!("imp_{}_voice.wav", *media_export_seq));
        if std::fs::write(&wav_path, &wav).is_ok() {
            out.push(MigrationMediaImport {
                thread_id: thread_id.to_owned(),
                server_or_local_id: server_id.to_owned(),
                media_type: 15,
                file_path: wav_path.to_string_lossy().into_owned(),
            });
        }
    }
    if raw.len() >= 10 {
        *media_export_seq += 1;
        let silk_path = staging_dir.join(format!("imp_{}_voice.silk", *media_export_seq));
        if std::fs::write(&silk_path, raw).is_ok() {
            out.push(MigrationMediaImport {
                thread_id: thread_id.to_owned(),
                server_or_local_id: server_id.to_owned(),
                media_type: 15,
                file_path: silk_path.to_string_lossy().into_owned(),
            });
        }
    }
}

fn sk_buffer_bytes(fields: &[p::Field], number: u32, expected_len: usize) -> Vec<u8> {
    let Some(raw) = opt_bytes(fields, number) else {
        return Vec::new();
    };
    if let Ok(nested) = p::decode(raw) {
        if let Some(buf) = opt_bytes(&nested, 2) {
            return buf.to_vec();
        }
    }
    if expected_len > 0 && raw.len() == expected_len {
        return raw.to_vec();
    }
    Vec::new()
}

fn convert_bak_msg_list(
    raw_bytes: &[u8],
    key: &[u8],
    own_account: &str,
    fallback_thread: &str,
    staging_dir: &Path,
    media_export_seq: &mut u64,
) -> Result<ConvertedBatch> {
    // Try direct decode first; if it fails or produces 0 items, try AES-128-ECB decrypt.
    let decoded = decode_bak_list_fields(raw_bytes).or_else(|| {
        aes_128_ecb_decrypt_pkcs7(raw_bytes, key).and_then(|plain| decode_bak_list_fields(&plain))
    });
    let Some(items) = decoded else {
        return Ok(ConvertedBatch {
            commands: Vec::new(),
            media_links: Vec::new(),
            inline_media: Vec::new(),
        });
    };

    let mut commands = Vec::with_capacity(items.len());
    let mut media_links = Vec::new();
    let mut inline_media = Vec::new();
    for (idx, item_bytes) in items.into_iter().enumerate() {
        let Ok(f) = p::decode(&item_bytes) else {
            continue;
        };
        let msg_type = opt_u32(&f, 1).unwrap_or(0);
        let client_msg_id = opt_str(&f, 2).unwrap_or_default();
        let mut from_user = sk_str(&f, 3);
        let mut to_user = sk_str(&f, 4);
        let mut content = sk_str(&f, 5);
        let msg_status = opt_u32(&f, 6).unwrap_or(3);
        let mill_time = opt_i64(&f, 18).unwrap_or(0);
        let mut create_time = opt_u32(&f, 7).unwrap_or(0);
        if create_time == 0 && mill_time > 0 {
            create_time = (mill_time / 1000) as u32;
        }
        let msg_source = opt_str(&f, 8).unwrap_or_default();
        let msg_id = opt_u32(&f, 9).unwrap_or(0);
        let mut new_msg_id = opt_u64(&f, 16).unwrap_or(0);
        let buf_len = opt_u32(&f, 14).unwrap_or(0) as usize;
        let inline_buf = sk_buffer_bytes(&f, 13, buf_len);

        if from_user.is_empty() && to_user.is_empty() {
            continue;
        }
        if from_user != own_account && to_user != own_account {
            if !fallback_thread.is_empty() {
                if from_user.ends_with("@chatroom") || from_user.ends_with("@im.chatroom") {
                    to_user = own_account.to_owned();
                } else {
                    if (fallback_thread.ends_with("@chatroom")
                        || fallback_thread.ends_with("@im.chatroom"))
                        && !from_user.is_empty()
                    {
                        let prefix = format!("{from_user}:\n");
                        if !content.starts_with(&prefix) {
                            content = format!("{prefix}{content}");
                        }
                    }
                    from_user = fallback_thread.to_owned();
                    to_user = own_account.to_owned();
                }
            } else {
                continue;
            }
        }
        let thread_id = if from_user == own_account {
            if !to_user.is_empty() && to_user != own_account {
                to_user.clone()
            } else if !fallback_thread.is_empty() {
                fallback_thread.to_owned()
            } else {
                to_user.clone()
            }
        } else if !from_user.is_empty() {
            from_user.clone()
        } else {
            fallback_thread.to_owned()
        };
        if new_msg_id == 0 {
            new_msg_id = deterministic_new_msg_id(
                &thread_id,
                create_time,
                msg_id,
                &client_msg_id,
                idx,
            );
        }

        // Collect media IDs attached to this item (field 11 = SKBuiltinString_t, field 12 = SKBuiltinInt_t).
        let media_ids: Vec<String> = f
            .iter()
            .filter(|field| field.number == 11)
            .filter_map(|field| match &field.value {
                p::Value::Bytes(b) => p::decode(b)
                    .ok()
                    .and_then(|nf| opt_str(&nf, 1))
                    .or_else(|| std::str::from_utf8(b).ok().map(str::to_owned)),
                _ => None,
            })
            .filter(|s| !s.is_empty())
            .collect();
        let media_types: Vec<u32> = f
            .iter()
            .filter(|field| field.number == 12)
            .filter_map(|field| match &field.value {
                p::Value::Bytes(b) => p::decode(b).ok().and_then(|nf| opt_u32(&nf, 1)),
                p::Value::Varint(v) => Some(*v as u32),
                _ => None,
            })
            .collect();
        let server_id_str = new_msg_id.to_string();
        if msg_type == 34 && media_ids.is_empty() && !inline_buf.is_empty() {
            stage_voice_media(
                &inline_buf,
                staging_dir,
                media_export_seq,
                &thread_id,
                &server_id_str,
                &mut inline_media,
            );
        }
        let mut paired_media: Vec<(u32, String)> = media_ids
            .into_iter()
            .enumerate()
            .map(|(midx, mid)| (media_types.get(midx).copied().unwrap_or(0), mid))
            .collect();
        if msg_type == 3 && paired_media.len() > 1 {
            paired_media.sort_by_key(|(mtype, mid)| {
                if *mtype == 1 || mid.ends_with("_thumb") {
                    0u8
                } else if *mtype == 3 || mid.ends_with("_hd") {
                    2u8
                } else {
                    1u8
                }
            });
        }
        for (mtype, mid) in paired_media {
            media_links.push((thread_id.clone(), server_id_str.clone(), msg_type, mtype, mid));
        }

        // Build synthetic AddMessage (wire::decode_add_message format).
        let sk = |num: u32, s: &str| -> Result<Vec<u8>> {
            let inner = p::message(&[p::bytes(1, s.as_bytes())])?;
            Ok(p::bytes(num, &inner))
        };
        let mut fields = vec![
            p::uint(1, u64::from(msg_id)),
            sk(2, &from_user)?,
            sk(3, &to_user)?,
            p::uint(4, u64::from(msg_type)),
            sk(5, &content)?,
            p::uint(6, u64::from(msg_status)),
            p::uint(7, 0),
            p::bytes(8, &p::buffer(&inline_buf)),
            p::uint(9, u64::from(create_time)),
            p::uint(12, new_msg_id),
        ];
        if !msg_source.is_empty() {
            fields.push(p::bytes(10, msg_source.as_bytes()));
        }
        let add_msg_bytes = p::message(&fields)?;
        commands.push(wire::SyncCommand {
            id: 5,
            payload: add_msg_bytes,
        });
    }

    Ok(ConvertedBatch {
        commands,
        media_links,
        inline_media,
    })
}

fn decode_bak_list_fields(raw: &[u8]) -> Option<Vec<Vec<u8>>> {
    let f = p::decode(raw).ok()?;
    let items: Vec<Vec<u8>> = f
        .iter()
        .filter(|field| field.number == 2)
        .filter_map(|field| match &field.value {
            p::Value::Bytes(b) => Some(b.clone()),
            _ => None,
        })
        .collect();
    if items.is_empty() && opt_u32(&f, 1).unwrap_or(0) > 0 {
        return None;
    }
    Some(items)
}

fn build_backup_general_info() -> Result<Vec<u8>> {
    // BackupStartGeneralInfo: 1:DeviceID, 2:DeviceName, 3:Model, 4:SystemName, 5:SystemVersion, 6:WechatVersion(u32), 7:DeviceFreeSpace(u64)
    p::message(&[
        p::bytes(1, b"LiteTalk-iOS"),
        p::bytes(2, b"iPhone"),
        p::bytes(3, b"iPhone"),
        p::bytes(4, b"iOS"),
        p::bytes(5, b"18.0"),
        p::uint(6, WECHAT_IOS_CLIENT_VERSION),
        p::uint(7, 20 * 1024 * 1024 * 1024),
    ])
}

fn verify_auth_secret(encrypted: &[u8], key: &[u8], expected: &[u8]) -> bool {
    if rc4_crypt(encrypted, key) == expected {
        return true;
    }
    aes_128_ecb_decrypt_pkcs7(encrypted, key)
        .map(|plain| plain == expected)
        .unwrap_or(false)
}

fn ipv4_same_subnet24(a: std::net::Ipv4Addr, b: std::net::Ipv4Addr) -> bool {
    let ao = a.octets();
    let bo = b.octets();
    ao[0] == bo[0] && ao[1] == bo[1] && ao[2] == bo[2]
}

fn is_usable_lan_ipv4(ip: std::net::Ipv4Addr) -> bool {
    !ip.is_loopback() && !ip.is_unspecified() && !ip.is_link_local() && !ip.is_multicast()
}

pub(crate) async fn bind_local_migration_listener(
    phone_ip_hint: &str,
    extra_local_ips: &[String],
) -> Result<(tokio::net::TcpListener, Vec<ConnectInfoEndpoint>)> {
    let listener = tokio::net::TcpListener::bind("0.0.0.0:0")
        .await
        .context("绑定本地局域网接收端口失败")?;
    let port = listener
        .local_addr()
        .context("读取本地监听端口失败")?
        .port();

    let hint_v4 = phone_ip_hint.trim().parse::<std::net::Ipv4Addr>().ok();
    let mut candidate_ips: Vec<std::net::Ipv4Addr> = Vec::new();
    fn push_unique_lan_ip(list: &mut Vec<std::net::Ipv4Addr>, ip: std::net::Ipv4Addr) {
        if is_usable_lan_ipv4(ip) && !list.contains(&ip) {
            list.push(ip);
        }
    }

    if let Some(hint) = hint_v4 {
        if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
            if sock.connect((hint, 80)).is_ok() {
                if let Ok(SocketAddr::V4(addr)) = sock.local_addr() {
                    push_unique_lan_ip(&mut candidate_ips, *addr.ip());
                }
            }
        }
    }
    for raw in extra_local_ips {
        if let Ok(ip) = raw.trim().parse::<std::net::Ipv4Addr>() {
            push_unique_lan_ip(&mut candidate_ips, ip);
        }
    }
    if candidate_ips.is_empty() {
        if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
            if sock.connect(("223.5.5.5", 80)).is_ok() {
                if let Ok(SocketAddr::V4(addr)) = sock.local_addr() {
                    push_unique_lan_ip(&mut candidate_ips, *addr.ip());
                }
            }
        }
    }

    ensure!(
        !candidate_ips.is_empty(),
        "未检测到可用的 Wi-Fi 局域网地址，请确认本机已连接与手机相同的 Wi-Fi"
    );

    if let Some(hint) = hint_v4 {
        candidate_ips.sort_by_key(|ip| {
            if ipv4_same_subnet24(*ip, hint) {
                0
            } else if ip.is_private() {
                1
            } else {
                2
            }
        });
    }

    let endpoints = candidate_ips
        .into_iter()
        .take(4)
        .map(|ip| ConnectInfoEndpoint {
            ip: ip.to_string(),
            ports: vec![port],
        })
        .collect();
    Ok((listener, endpoints))
}

async fn run_migration_server_session(
    listener: tokio::net::TcpListener,
    ticket: MigrationTicket,
    staging_dir: PathBuf,
    state_arc: Arc<Mutex<MigrationRuntimeState>>,
    cancel: Arc<AtomicBool>,
) -> Result<()> {
    tokio::fs::create_dir_all(&staging_dir).await?;

    let wait_deadline = Instant::now() + Duration::from_secs(90);
    let mut stream = loop {
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }
        if Instant::now() >= wait_deadline {
            bail!("等待手机微信建立局域网连接超时（90秒），请确认两台设备在同一 Wi-Fi 并允许「本地网络」权限");
        }
        tokio::select! {
            res = listener.accept() => {
                let (s, _) = res.context("接收手机局域网连接失败")?;
                let _ = s.set_nodelay(true);
                break s;
            }
            _ = tokio::time::sleep(Duration::from_millis(300)) => {}
        }
    };

    {
        let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
        st.phase = "authenticating".to_owned();
        st.phase_label = "手机已连接，正在进行安全认证…".to_owned();
    }

    // 1. Auth Step 0 (phone sends PacketAuthenticateRequest step=0 with encrypted hello)
    let (seq0, pkt_type0, plain0, mut framed) =
        tokio::time::timeout(Duration::from_secs(15), read_gsmw_frame(&mut stream, &ticket.key))
            .await
            .context("等待手机端首包安全认证超时")??;
    ensure!(pkt_type0 == PKT_AUTH_REQ, "收到异常认证包类型 ({pkt_type0})");
    let f0 = p::decode(&plain0)?;
    let step0 = opt_u32(&f0, 1).unwrap_or(u32::MAX);
    ensure!(step0 == 0, "手机端认证步骤异常 (step={step0})");
    let req_id0 = opt_str(&f0, 2).unwrap_or_default();
    if !req_id0.is_empty() {
        ensure!(req_id0 == ticket.id, "迁移会话 ID 不匹配");
    }
    let hello_enc = opt_bytes(&f0, 3).unwrap_or_default();
    ensure!(
        verify_auth_secret(hello_enc, &ticket.key, ticket.hello.as_bytes()),
        "手机端安全密钥校验失败（hello 不匹配）"
    );
    let req_ver = opt_u32(&f0, 4).unwrap_or(3);
    let ok_enc = rc4_crypt(ticket.ok.as_bytes(), &ticket.key);
    let auth_resp0 = p::message(&[
        p::uint(1, 0),                             // step = 0
        p::uint(2, 0),                             // status = 0
        p::bytes(3, ticket.id.as_bytes()),         // id
        p::bytes(4, &ok_enc),                      // encrypted ok
        p::uint(5, u64::from(req_ver.clamp(1, 3))), // version <= 3 forces BakChatMsgList
        p::uint(6, 22),                            // type = 22
        p::uint(7, 0),                             // supportExt = 0 (standard BakChatMsgList)
    ])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            seq0,
            PKT_AUTH_RESP,
            &auth_resp0,
            &ticket.key,
            framed,
        )?)
        .await?;

    // 2. Auth Step 1 (phone confirms with step=1 + encrypted ok)
    let (seq1, pkt_type1, plain1, was_framed1) =
        tokio::time::timeout(Duration::from_secs(15), read_gsmw_frame(&mut stream, &ticket.key))
            .await
            .context("等待手机端二次安全确认超时")??;
    framed = was_framed1;
    ensure!(pkt_type1 == PKT_AUTH_REQ, "收到异常二次认证包 ({pkt_type1})");
    let f1 = p::decode(&plain1)?;
    let step1 = opt_u32(&f1, 1).unwrap_or(u32::MAX);
    ensure!(step1 == 1, "手机端二次认证步骤异常 (step={step1})");
    let ok_in = opt_bytes(&f1, 3).unwrap_or_default();
    ensure!(
        verify_auth_secret(ok_in, &ticket.key, ticket.ok.as_bytes()),
        "手机端二次密钥校验失败"
    );
    let auth_resp1 = p::message(&[
        p::uint(1, 1),                     // step = 1
        p::uint(2, 0),                     // status = 0
        p::bytes(3, ticket.id.as_bytes()), // id
        p::bytes(4, &ok_enc),              // encrypted ok
    ])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            seq1,
            PKT_AUTH_RESP,
            &auth_resp1,
            &ticket.key,
            framed,
        )?)
        .await?;

    // Notify phone WXGBackupLogic to start WXGBackupMigratePCLogic (command = 13).
    let mut server_seq: u32 = 1;
    let migrate_cmd = p::message(&[p::uint(1, 13)])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            server_seq,
            PKT_COMMAND_REQ,
            &migrate_cmd,
            &ticket.key,
            framed,
        )?)
        .await?;
    server_seq += 1;

    {
        let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
        st.phase = "negotiating".to_owned();
        st.phase_label = "正在等待手机发送导出清单…".to_owned();
    }

    // 3. Wait for BackupStartRequest (3), answering heartbeats and command requests if interleaved.
    let start_deadline = Instant::now() + Duration::from_secs(60);
    loop {
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }
        ensure!(
            Instant::now() < start_deadline,
            "等待手机端发起导出清单超时"
        );
        let (in_seq, pkt_type, plain, was_framed) =
            tokio::time::timeout(Duration::from_secs(15), read_gsmw_frame(&mut stream, &ticket.key))
                .await
                .context("等待手机端 BackupStartRequest 超时")??;
        framed = was_framed;
        match pkt_type {
            PKT_HEARTBEAT_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let ack = opt_u64(&f, 1).unwrap_or(0);
                let resp = p::message(&[p::uint(1, ack), p::uint(2, 0)])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_HEARTBEAT_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_COMMAND_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let cmd = opt_i32(&f, 1).unwrap_or(0);
                if cmd == 5 {
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    st.active = false;
                    st.cancelled = true;
                    st.phase = "cancelled".to_owned();
                    st.phase_label = "手机端已取消导出".to_owned();
                    return Ok(());
                }
                let resp = p::message(&[p::uint(1, cmd as u64)])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_COMMAND_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_COMMAND_RESP | PKT_HEARTBEAT_RESP => {}
            PKT_CANCEL_REQ => {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                st.active = false;
                st.cancelled = true;
                st.phase = "cancelled".to_owned();
                st.phase_label = "手机端已取消导出".to_owned();
                return Ok(());
            }
            PKT_START_REQ => {
                let f = p::decode(&plain)?;
                let req_id = opt_str(&f, 1).unwrap_or_default();
                if !req_id.is_empty() {
                    ensure!(req_id == ticket.id, "BackupStartRequest 会话 ID 不匹配");
                }
                // WeChat 8.0.81 BackupStartRequest:
                // 1=id, 2=bigDataSize, 3=sessionCount, 4=msgCount, 5=generalInfo, 6=dataSize
                let big_data_size = opt_u64(&f, 2).unwrap_or(0);
                let session_count = opt_u64(&f, 3).unwrap_or(0);
                let _msg_count = opt_u64(&f, 4).unwrap_or(0);
                let data_size = opt_u64(&f, 6).unwrap_or(0);
                let expected_bytes = big_data_size.max(data_size);
                {
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    if expected_bytes > 0 {
                        st.total_bytes = expected_bytes;
                    }
                    if session_count > 0 {
                        st.total_sessions = session_count as u32;
                    }
                    st.phase = "receiving".to_owned();
                    st.phase_label = "正在接收手机导出的聊天记录…".to_owned();
                }
                let general_info = build_backup_general_info()?;
                // WeChat 8.0.81 BackupStartResponse:
                // 1=id, 2=totalCount(sessionCount), 3=totalSize(dataSize), 4=status, 5=networkState, 6=bigDataSize, 7=generalInfo
                let mut resp_fields = vec![
                    p::bytes(1, ticket.id.as_bytes()),
                    p::uint(2, session_count),
                    p::uint(3, data_size),
                    p::uint(4, 0), // status = 0
                    p::uint(5, 0), // network_state = 0
                ];
                if big_data_size > 0 {
                    resp_fields.push(p::uint(6, big_data_size));
                }
                resp_fields.push(p::bytes(7, &general_info));
                let start_resp = p::message(&resp_fields)?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_START_RESP,
                        &start_resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
                break;
            }
            _ => {}
        }
    }

    run_migration_data_loop(
        &mut stream,
        server_seq,
        &ticket,
        &staging_dir,
        state_arc,
        cancel,
        framed,
    )
    .await
}

async fn run_migration_session(
    ticket: MigrationTicket,
    staging_dir: PathBuf,
    state_arc: Arc<Mutex<MigrationRuntimeState>>,
    cancel: Arc<AtomicBool>,
) -> Result<()> {
    tokio::fs::create_dir_all(&staging_dir).await?;
    let mut stream = connect_best_endpoint(&ticket.endpoints).await?;
    let mut seq: u32 = 1;
    let mut framed = true;

    // 1. PacketAuthenticateRequest Step 0
    {
        let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
        st.phase = "authenticating".to_owned();
        st.phase_label = "正在进行安全认证…".to_owned();
    }
    let hello_enc = rc4_crypt(ticket.hello.as_bytes(), &ticket.key);
    let auth_req0 = p::message(&[
        p::uint(1, 0),                      // step = 0
        p::bytes(2, ticket.id.as_bytes()),  // id
        p::bytes(3, &hello_enc),            // data
        p::uint(4, 3),                      // version = 3
        p::uint(5, 0),                      // type = 0 (isClientRestart = false, fresh migration)
        p::uint(6, 0),                      // supportExt = 0 (standard BakChatMsgList)
    ])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            seq,
            PKT_AUTH_REQ,
            &auth_req0,
            &ticket.key,
            framed,
        )?)
        .await?;
    seq += 1;

    // 2. PacketAuthenticateResponse
    let auth_deadline = Instant::now() + Duration::from_secs(20);
    let resp_plain = loop {
        let remaining = auth_deadline
            .checked_duration_since(Instant::now())
            .filter(|d| !d.is_zero())
            .ok_or_else(|| anyhow!("等待原手机认证响应超时"))?;
        let (in_seq, resp_type, plain, was_framed) =
            tokio::time::timeout(remaining, read_gsmw_frame(&mut stream, &ticket.key))
                .await
                .context("等待原手机认证响应超时")??;
        framed = was_framed;
        match resp_type {
            PKT_HEARTBEAT_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let ack = opt_u64(&f, 1).unwrap_or(0);
                let resp = p::message(&[p::uint(1, ack), p::uint(2, 0)])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_HEARTBEAT_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_CANCEL_REQ => {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                st.active = false;
                st.cancelled = true;
                st.phase = "cancelled".to_owned();
                st.phase_label = "原手机已取消迁移".to_owned();
                return Ok(());
            }
            PKT_AUTH_RESP => break plain,
            other => bail!("认证响应包类型异常 ({other})"),
        }
    };
    let auth_resp_f = p::decode(&resp_plain)?;
    let status = opt_i32(&auth_resp_f, 2).unwrap_or(-1);
    ensure!(status == 0, "原手机拒绝认证 (status={status})");
    let resp_id = opt_str(&auth_resp_f, 3).unwrap_or_default();
    ensure!(resp_id == ticket.id, "迁移会话 ID 不匹配");
    let ok_enc = opt_bytes(&auth_resp_f, 4).unwrap_or_default();
    let ok_dec = rc4_crypt(ok_enc, &ticket.key);
    ensure!(
        ok_dec == ticket.ok.as_bytes(),
        "安全认证密钥校验失败，请重新生成迁移二维码"
    );

    // 3. PacketAuthenticateRequest Step 1
    let ok_enc_out = rc4_crypt(ticket.ok.as_bytes(), &ticket.key);
    let auth_req1 = p::message(&[
        p::uint(1, 1),
        p::bytes(2, ticket.id.as_bytes()),
        p::bytes(3, &ok_enc_out),
        p::uint(4, 0),
        p::uint(5, 0),
        p::uint(6, 0),
    ])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            seq,
            PKT_AUTH_REQ,
            &auth_req1,
            &ticket.key,
            framed,
        )?)
        .await?;
    seq += 1;

    // 4. BackupStartRequest (type = 3)
    let general_info = build_backup_general_info()?;
    let start_req = p::message(&[
        p::bytes(1, ticket.id.as_bytes()),
        p::bytes(5, &general_info),
        p::uint(7, 0),
    ])?;
    stream
        .write_all(&encode_lan_cs_gsmw_frame(
            seq,
            PKT_START_REQ,
            &start_req,
            &ticket.key,
            framed,
        )?)
        .await?;
    seq += 1;

    {
        let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
        st.phase = "negotiating".to_owned();
        st.phase_label = "正在协商会话列表…".to_owned();
    }

    run_migration_data_loop(
        &mut stream,
        seq,
        &ticket,
        &staging_dir,
        state_arc,
        cancel,
        framed,
    )
    .await
}

#[derive(Default)]
struct PendingMsgBuffers {
    in_flight: HashMap<String, Vec<u8>>,
    queues: HashMap<String, VecDeque<Vec<u8>>>,
    total_bytes: usize,
}

impl PendingMsgBuffers {
    fn distinct_ids_allows(&self, data_id: &str) -> bool {
        self.in_flight.contains_key(data_id)
            || self.queues.contains_key(data_id)
            || self.in_flight.len().saturating_add(self.queues.len()) < MAX_QUEUED_MSG_DATA_IDS
    }

    fn push_complete(&mut self, data_id: String, chunk: Vec<u8>) -> Result<()> {
        ensure!(
            chunk.len() <= MAX_MSG_LIST_BYTES,
            "单条迁移消息分片超出大小上限"
        );
        ensure!(
            self.distinct_ids_allows(&data_id),
            "迁移待匹配消息队列键数量超出上限"
        );
        let next_total = self
            .total_bytes
            .checked_add(chunk.len())
            .filter(|&n| n <= MAX_QUEUED_MSG_LIST_TOTAL_BYTES)
            .ok_or_else(|| anyhow!("迁移待匹配消息缓冲区超出内存上限"))?;
        self.total_bytes = next_total;
        self.queues.entry(data_id).or_default().push_back(chunk);
        Ok(())
    }

    fn write_fragment(
        &mut self,
        data_id: String,
        start: usize,
        plain_chunk: &[u8],
        total_size: u64,
        is_final: bool,
    ) -> Result<()> {
        let end = start
            .checked_add(plain_chunk.len())
            .ok_or_else(|| anyhow!("迁移消息分片偏移溢出"))?;
        let decl = usize::try_from(total_size)
            .map_err(|_| anyhow!("迁移消息声明大小超出范围"))?;
        let cap = decl.max(end);
        ensure!(
            cap <= MAX_MSG_LIST_BYTES,
            "单条迁移消息重组缓冲区超出大小上限"
        );
        ensure!(
            self.distinct_ids_allows(&data_id),
            "迁移待匹配消息队列键数量超出上限"
        );
        let old_len = self.in_flight.get(&data_id).map_or(0, Vec::len);
        if end > old_len {
            let delta = end - old_len;
            let next_total = self
                .total_bytes
                .checked_add(delta)
                .filter(|&n| n <= MAX_QUEUED_MSG_LIST_TOTAL_BYTES)
                .ok_or_else(|| anyhow!("迁移待匹配消息缓冲区超出内存上限"))?;
            self.total_bytes = next_total;
        }
        let buf = self.in_flight.entry(data_id.clone()).or_default();
        if buf.len() < end {
            buf.resize(end, 0);
        }
        buf[start..end].copy_from_slice(plain_chunk);
        if is_final {
            if let Some(mut finished_buf) = self.in_flight.remove(&data_id) {
                if decl > 0 && finished_buf.len() > decl {
                    let removed = finished_buf.len() - decl;
                    finished_buf.truncate(decl);
                    self.total_bytes = self.total_bytes.saturating_sub(removed);
                }
                self.queues.entry(data_id).or_default().push_back(finished_buf);
            }
        }
        Ok(())
    }

    fn take_next(&mut self, msg_data_id: &str) -> Option<Vec<u8>> {
        if msg_data_id.is_empty() {
            return None;
        }
        let mut popped = None;
        let mut remove_empty_queue = false;
        if let Some(q) = self.queues.get_mut(msg_data_id) {
            popped = q.pop_front();
            remove_empty_queue = q.is_empty();
        }
        if remove_empty_queue {
            self.queues.remove(msg_data_id);
        }
        let bytes = popped.or_else(|| self.in_flight.remove(msg_data_id));
        if let Some(ref b) = bytes {
            self.total_bytes = self.total_bytes.saturating_sub(b.len());
        }
        bytes
    }
}

async fn run_migration_data_loop(
    stream: &mut TcpStream,
    mut seq: u32,
    ticket: &MigrationTicket,
    staging_dir: &Path,
    state_arc: Arc<Mutex<MigrationRuntimeState>>,
    cancel: Arc<AtomicBool>,
    framed: bool,
) -> Result<()> {
    let mut msg_buffers = PendingMsgBuffers::default();
    let mut media_files: HashMap<String, (PathBuf, u64)> = HashMap::new();
    let mut cleanup_guard = StagingCleanupGuard(Vec::new());
    let mut seen_sessions: HashSet<String> = HashSet::new();
    let mut media_export_seq: u64 = 0;
    let mut last_speed_at = Instant::now();
    let mut bytes_since_speed: u64 = 0;
    let mut heartbeat_ack: u64 = 1;
    let mut last_io_at = Instant::now();
    let mut session_result: Result<()> = Ok(());

    loop {
        if cancel.load(Ordering::Acquire) {
            let cancel_req = p::message(&[
                p::bytes(1, ticket.id.as_bytes()),
                p::uint(2, 1),
            ])?;
            let _ = stream
                .write_all(&encode_lan_cs_gsmw_frame(
                    seq,
                    PKT_CANCEL_REQ,
                    &cancel_req,
                    &ticket.key,
                    framed,
                )?)
                .await;
            break;
        }

        let frame_res = tokio::time::timeout(
            Duration::from_secs(12),
            read_gsmw_frame(stream, &ticket.key),
        )
        .await;

        let (in_seq, pkt_type, plain, _was_framed) = match frame_res {
            Ok(Ok(frame)) => {
                last_io_at = Instant::now();
                frame
            }
            Ok(Err(err)) => {
                let st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                if st.finished || st.cancelled {
                    break;
                }
                session_result = Err(err.context("局域网传输读取中断"));
                break;
            }
            Err(_) => {
                if last_io_at.elapsed() >= Duration::from_secs(60) {
                    session_result = Err(anyhow!("等待原手机数据超时（60秒无响应）"));
                    break;
                }
                let hb = p::message(&[p::uint(1, heartbeat_ack)])?;
                heartbeat_ack += 1;
                if let Err(err) = stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        seq,
                        PKT_HEARTBEAT_REQ,
                        &hb,
                        &ticket.key,
                        framed,
                    )?)
                    .await
                {
                    session_result = Err(err.into());
                    break;
                }
                seq += 1;
                continue;
            }
        };

        match pkt_type {
            PKT_START_RESP => {
                let f = p::decode(&plain)?;
                let status = opt_i32(&f, 4).unwrap_or(0);
                if status != 0 {
                    session_result = Err(anyhow!("原手机启动迁移失败 (status={status})"));
                    break;
                }
                let total_size = opt_u64(&f, 3)
                    .filter(|&v| v > 0)
                    .or_else(|| opt_u64(&f, 6))
                    .unwrap_or(0);
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                if total_size > 0 {
                    st.total_bytes = total_size;
                }
                st.phase = "receiving".to_owned();
                st.phase_label = "正在接收聊天记录…".to_owned();
            }
            PKT_CANCEL_REQ => {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                cleanup_unconsumed_state(&mut st);
                st.active = false;
                st.cancelled = true;
                st.phase = "cancelled".to_owned();
                st.phase_label = "原手机已取消迁移".to_owned();
                break;
            }
            PKT_HEARTBEAT_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let ack = opt_u64(&f, 1).unwrap_or(0);
                let resp = p::message(&[p::uint(1, ack), p::uint(2, 0)])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_HEARTBEAT_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_HEARTBEAT_RESP => {}
            PKT_REQUEST_SESSION => {
                let f = p::decode(&plain)?;
                let mut sessions = Vec::new();
                let mut intervals: Vec<i64> = Vec::new();
                for field in &f {
                    match (field.number, &field.value) {
                        (1, p::Value::Bytes(b)) => {
                            if let Ok(s) = std::str::from_utf8(b) {
                                sessions.push(s.to_owned());
                            }
                        }
                        (2, p::Value::Varint(v)) => intervals.push(*v as i64),
                        (2, p::Value::Bytes(b)) => {
                            for v in decode_packed_varints(b) {
                                intervals.push(v as i64);
                            }
                        }
                        _ => {}
                    }
                }
                for pair in intervals.chunks_exact_mut(2) {
                    if pair[1] == 0 {
                        pair[1] = i64::MAX;
                    }
                }
                {
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    st.total_sessions = sessions.len() as u32;
                    st.phase = "receiving".to_owned();
                    st.phase_label = format!("正在接收 {} 个会话的聊天记录…", sessions.len());
                }
                let mut resp_fields: Vec<Vec<u8>> = sessions
                    .iter()
                    .map(|s| p::bytes(1, s.as_bytes()))
                    .collect();
                for &v in &intervals {
                    resp_fields.push(p::uint(2, v as u64));
                }
                let resp = p::message(&resp_fields)?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_REQUEST_SESSION_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_DATA_PUSH => {
                let f = p::decode(&plain)?;
                let data_id = opt_str(&f, 1).unwrap_or_default();
                let data_type = opt_i32(&f, 2).unwrap_or(0);
                let data_size32 = opt_i32(&f, 3).unwrap_or(0).max(0) as u64;
                let start32 = opt_i32(&f, 4).unwrap_or(0).max(0) as u64;
                let end32 = opt_i32(&f, 5).unwrap_or(0).max(0) as u64;
                let total_size = opt_u64(&f, 10).filter(|&v| v > 0).unwrap_or(data_size32);
                let (start_offset, end_offset) = match (opt_u64(&f, 11), opt_u64(&f, 12)) {
                    (Some(s64), Some(e64)) => (s64, e64),
                    _ => (start32, end32),
                };
                let checksum = opt_u32(&f, 6).unwrap_or(0);
                let chunk = opt_bytes(&f, 7).unwrap_or_default();
                let fragment_size = end_offset.saturating_sub(start_offset) as usize;
                let is_final = total_size > 0 && end_offset >= total_size;
                let skip_zero_media = data_type == 2
                    && (data_id == "0"
                        || data_id.starts_with("0_")
                        || data_id.starts_with("enc_0_"));

                if !data_id.is_empty() && !skip_zero_media && !chunk.is_empty() && fragment_size > 0 {
                    let plain_chunk = decrypt_data_push_chunk(
                        chunk,
                        &ticket.key,
                        ticket.encry_flag,
                        fragment_size,
                        is_final,
                        checksum,
                    );
                    let chunk_len = plain_chunk.len() as u64;
                    if data_type == 1 {
                        if start_offset == 0
                            && (is_final || total_size == 0 || chunk_len >= total_size)
                        {
                            msg_buffers.push_complete(data_id.clone(), plain_chunk)?;
                        } else {
                            let start = usize::try_from(start_offset)
                                .map_err(|_| anyhow!("迁移消息分片偏移超出范围"))?;
                            msg_buffers.write_fragment(
                                data_id.clone(),
                                start,
                                &plain_chunk,
                                total_size,
                                is_final,
                            )?;
                        }
                    } else if data_type == 2
                        && (start_offset as usize).saturating_add(plain_chunk.len())
                            <= MAX_MEDIA_FILE_BYTES
                    {
                        let safe_name = sanitize_staging_filename(&data_id);
                        let path = staging_dir.join(format!("src_{safe_name}.bin"));
                        let mut file = std::fs::OpenOptions::new()
                            .create(true)
                            .write(true)
                            .open(&path)?;
                        file.seek(SeekFrom::Start(start_offset))?;
                        file.write_all(&plain_chunk)?;
                        if is_final
                            && total_size > 0
                            && total_size <= MAX_MEDIA_FILE_BYTES as u64
                        {
                            if let Ok(meta) = file.metadata() {
                                if meta.len() > total_size {
                                    let _ = file.set_len(total_size);
                                }
                            }
                        }
                        if !media_files.contains_key(&data_id) {
                            cleanup_guard.0.push(path.clone());
                        }
                        media_files.insert(data_id.clone(), (path, total_size.max(end_offset)));
                    }

                    bytes_since_speed += chunk_len;
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    st.received_bytes += chunk_len;
                    if st.total_bytes < st.received_bytes {
                        st.total_bytes = st.received_bytes;
                    }
                    let elapsed = last_speed_at.elapsed();
                    if elapsed >= Duration::from_millis(500) {
                        let secs = elapsed.as_secs_f64().max(0.1);
                        st.speed_bytes_per_sec = (bytes_since_speed as f64 / secs) as u64;
                        bytes_since_speed = 0;
                        last_speed_at = Instant::now();
                    }
                }

                let ack = p::message(&[
                    p::bytes(1, data_id.as_bytes()),
                    p::uint(2, data_type as u64),
                    p::uint(3, start32),
                    p::uint(4, end32),
                    p::uint(5, 0), // status = 0
                ])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_DATA_RESP,
                        &ack,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_SVR_ID_REQ => {
                // Echo exact fields back in PacketSvrIDResponse (type = 14) per BackupMoveRecoverServer.P().
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_SVR_ID_RESP,
                        &plain,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_DATA_TAG => {
                let f = p::decode(&plain)?;
                let bak_chat_name = opt_str(&f, 1).unwrap_or_default();
                let start_time = opt_i64(&f, 2).unwrap_or(0);
                let end_time = opt_i64(&f, 3).unwrap_or(0);
                let msg_data_id = opt_str(&f, 4).unwrap_or_default();
                let nick_name = opt_str(&f, 5).unwrap_or_default();
                let package_size = opt_u64(&f, 7).unwrap_or(0);

                let raw_list = msg_buffers.take_next(&msg_data_id);

                if let Some(raw_bytes) = raw_list.filter(|b| !b.is_empty()) {
                    let converted = convert_bak_msg_list(
                        &raw_bytes,
                        &ticket.key,
                        &ticket.own_account,
                        &bak_chat_name,
                        staging_dir,
                        &mut media_export_seq,
                    )?;
                    let mut projected_rows = Vec::new();
                    for chunk in converted.commands.chunks(256) {
                        if let Ok((msgs, ..)) =
                            crate::project_commands(chunk.to_vec(), &ticket.own_account)
                        {
                            projected_rows.extend(msgs);
                        } else {
                            for cmd in chunk {
                                if let Ok((msgs, ..)) = crate::project_commands(
                                    vec![cmd.clone()],
                                    &ticket.own_account,
                                ) {
                                    projected_rows.extend(msgs);
                                }
                            }
                        }
                    }

                    let mut new_media = converted.inline_media;
                    for (thread_id, server_id, msg_type, mtype, mid) in converted.media_links {
                        let resolved_path = media_files.get(&mid).map(|(p, _)| p).or_else(|| {
                            mid.strip_prefix("ref://").and_then(|rest| {
                                let base = rest.split('#').next().unwrap_or(rest);
                                let mut parts = base.splitn(4, ':');
                                let _conv = parts.next()?;
                                let _svrid = parts.next()?;
                                let _mt = parts.next()?;
                                let ref_mid = parts.next()?;
                                media_files.get(ref_mid).map(|(p, _)| p)
                            })
                        });
                        if let Some(src_path) = resolved_path {
                            if msg_type == 34 {
                                const MAX_MIGRATION_VOICE_BYTES: u64 = 16 * 1024 * 1024;
                                if let Ok(file) = std::fs::File::open(src_path) {
                                    if file
                                        .metadata()
                                        .is_ok_and(|m| m.is_file() && m.len() <= MAX_MIGRATION_VOICE_BYTES)
                                    {
                                        let mut raw_voice = Vec::new();
                                        if std::io::Read::take(file, MAX_MIGRATION_VOICE_BYTES + 1)
                                            .read_to_end(&mut raw_voice)
                                            .is_ok()
                                            && (raw_voice.len() as u64) <= MAX_MIGRATION_VOICE_BYTES
                                        {
                                            stage_voice_media(
                                                &raw_voice,
                                                staging_dir,
                                                &mut media_export_seq,
                                                &thread_id,
                                                &server_id,
                                                &mut new_media,
                                            );
                                            continue;
                                        }
                                    }
                                }
                            }
                            media_export_seq += 1;
                            let safe_name = sanitize_staging_filename(&mid);
                            let imp_path =
                                staging_dir.join(format!("imp_{media_export_seq}_{safe_name}.bin"));
                            let staged_ok = std::fs::hard_link(src_path, &imp_path).is_ok()
                                || std::fs::copy(src_path, &imp_path).is_ok();
                            if staged_ok {
                                new_media.push(MigrationMediaImport {
                                    thread_id,
                                    server_or_local_id: server_id,
                                    media_type: mtype,
                                    file_path: imp_path.to_string_lossy().into_owned(),
                                });
                            }
                        }
                    }

                    if !bak_chat_name.is_empty() {
                        seen_sessions.insert(bak_chat_name.clone());
                    }
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    st.completed_sessions = seen_sessions.len() as u32;
                    st.current_session_name = if !nick_name.is_empty() {
                        nick_name.clone()
                    } else {
                        bak_chat_name.clone()
                    };
                    if !bak_chat_name.is_empty() && !nick_name.is_empty() {
                        st.pending_session_titles
                            .insert(bak_chat_name.clone(), nick_name);
                    }
                    st.imported_messages += projected_rows.len() as u64;
                    st.imported_media_files += new_media.len() as u64;
                    st.pending_messages.extend(projected_rows);
                    st.pending_media.extend(new_media);
                }

                let mut tag_resp_fields = vec![
                    p::bytes(1, bak_chat_name.as_bytes()),
                    p::uint(2, start_time as u64),
                    p::uint(3, end_time as u64),
                    p::bytes(4, msg_data_id.as_bytes()),
                ];
                if package_size > 0 {
                    tag_resp_fields.push(p::uint(5, package_size));
                }
                let tag_resp = p::message(&tag_resp_fields)?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_DATA_TAG_RESP,
                        &tag_resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_FINISH_REQ => {
                let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                st.active = false;
                st.finished = true;
                st.phase = "completed".to_owned();
                st.phase_label = "导入完成".to_owned();
                st.speed_bytes_per_sec = 0;
                break;
            }
            PKT_COMMAND_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let cmd = opt_i32(&f, 1).unwrap_or(0);
                if cmd == 5 {
                    let mut st = state_arc.lock().unwrap_or_else(|e| e.into_inner());
                    cleanup_unconsumed_state(&mut st);
                    st.active = false;
                    st.cancelled = true;
                    st.phase = "cancelled".to_owned();
                    st.phase_label = "原手机已取消迁移".to_owned();
                    break;
                }
                let resp = p::message(&[p::uint(1, cmd as u64)])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_COMMAND_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            PKT_FILTER_REQ => {
                let f = p::decode(&plain).unwrap_or_default();
                let bak_chat_name = opt_str(&f, 1).unwrap_or_default();
                let msg_data_id = opt_str(&f, 2).unwrap_or_default();
                let resp = p::message(&[
                    p::bytes(1, bak_chat_name.as_bytes()),
                    p::bytes(2, msg_data_id.as_bytes()),
                ])?;
                stream
                    .write_all(&encode_lan_cs_gsmw_frame(
                        in_seq,
                        PKT_FILTER_RESP,
                        &resp,
                        &ticket.key,
                        framed,
                    )?)
                    .await?;
            }
            _ => {}
        }
    }

    drop(cleanup_guard);

    session_result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn lan_cs_framed_roundtrip_auth_and_encrypted_packets() {
        let key = b"1234567890abcdef".to_vec();
        let auth_body = p::message(&[
            p::uint(1, 0),
            p::bytes(2, b"ticket_id"),
            p::bytes(3, b"hello"),
            p::uint(4, 3),
            p::uint(5, 0),
            p::uint(6, 0),
        ])
        .unwrap();
        let wired_auth =
            encode_lan_cs_gsmw_frame(7, PKT_AUTH_REQ, &auth_body, &key, true).unwrap();
        let outer_len = u32::from_be_bytes(wired_auth[0..4].try_into().unwrap()) as usize;
        assert_eq!(outer_len, wired_auth.len());
        assert_eq!(&wired_auth[4..8], GSMW_MAGIC);

        let start_body = p::message(&[
            p::bytes(1, b"ticket_id"),
            p::uint(2, 1024),
            p::uint(3, 5),
            p::uint(4, 120),
            p::uint(6, 4096),
        ])
        .unwrap();
        let wired_start =
            encode_lan_cs_gsmw_frame(8, PKT_START_REQ, &start_body, &key, true).unwrap();

        let mut combined = Vec::new();
        combined.extend_from_slice(&wired_auth);
        combined.extend_from_slice(&wired_start);
        let mut cursor = std::io::Cursor::new(combined);

        let (seq0, typ0, plain0, framed0) = read_gsmw_frame(&mut cursor, &key).await.unwrap();
        assert!(framed0);
        assert_eq!(seq0, 7);
        assert_eq!(typ0, PKT_AUTH_REQ);
        assert_eq!(plain0, auth_body);
        let f0 = p::decode(&plain0).unwrap();
        assert_eq!(opt_u32(&f0, 4), Some(3));
        assert_eq!(opt_u32(&f0, 5), Some(0));

        let (seq1, typ1, plain1, framed1) = read_gsmw_frame(&mut cursor, &key).await.unwrap();
        assert!(framed1);
        assert_eq!(seq1, 8);
        assert_eq!(typ1, PKT_START_REQ);
        assert_eq!(plain1, start_body);
        let f1 = p::decode(&plain1).unwrap();
        assert_eq!(opt_u64(&f1, 2), Some(1024));
        assert_eq!(opt_u64(&f1, 3), Some(5));
        assert_eq!(opt_u64(&f1, 4), Some(120));
        assert_eq!(opt_u64(&f1, 6), Some(4096));
    }

    #[tokio::test]
    async fn raw_gsmw_backward_compatible_and_rejects_bad_outer_len() {
        let key = b"1234567890abcdef".to_vec();
        let body = p::message(&[p::uint(1, 42)]).unwrap();
        let raw = encode_lan_cs_gsmw_frame(3, PKT_HEARTBEAT_REQ, &body, &key, false).unwrap();
        assert_eq!(&raw[0..4], GSMW_MAGIC);
        let mut cursor = std::io::Cursor::new(raw);
        let (seq, typ, plain, framed) = read_gsmw_frame(&mut cursor, &key).await.unwrap();
        assert!(!framed);
        assert_eq!(seq, 3);
        assert_eq!(typ, PKT_HEARTBEAT_REQ);
        assert_eq!(plain, body);

        // Zero outer length rejected.
        let mut bad_zero = std::io::Cursor::new(vec![0, 0, 0, 0]);
        assert!(read_gsmw_frame(&mut bad_zero, &key).await.is_err());

        // Mismatched outer length rejected.
        let mut framed_pkt =
            encode_lan_cs_gsmw_frame(1, PKT_AUTH_REQ, &body, &key, true).unwrap();
        let wrong_len = (framed_pkt.len() + 1) as u32;
        framed_pkt[0..4].copy_from_slice(&wrong_len.to_be_bytes());
        let mut bad_len = std::io::Cursor::new(framed_pkt);
        assert!(read_gsmw_frame(&mut bad_len, &key).await.is_err());
    }

    #[test]
    fn cancel_purges_unconsumed_imp_media_and_pending_buffers_enforce_memory_cap() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "lt_mig_pass9_{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&tmp_dir);
        let imp_file = tmp_dir.join("imp_42_deadbeef.jpg");
        let keep_file = tmp_dir.join("other_note.txt");
        std::fs::write(&imp_file, b"staged-image").unwrap();
        std::fs::write(&keep_file, b"keep").unwrap();

        let coord = MigrationCoordinator::default();
        {
            let mut st = coord.state.lock().unwrap();
            st.active = true;
            st.pending_messages.push(json!({"id": "1"}));
            st.pending_session_titles
                .insert("wxid_a".to_owned(), "Alice".to_owned());
            st.drained_message_keys
                .insert(("wxid_a".to_owned(), "1".to_owned()));
            st.pending_media.push(MigrationMediaImport {
                thread_id: "wxid_a".to_owned(),
                server_or_local_id: "1".to_owned(),
                media_type: 3,
                file_path: imp_file.to_string_lossy().into_owned(),
            });
            st.pending_media.push(MigrationMediaImport {
                thread_id: "wxid_a".to_owned(),
                server_or_local_id: "2".to_owned(),
                media_type: 3,
                file_path: keep_file.to_string_lossy().into_owned(),
            });
        }
        coord.cancel();
        assert!(!imp_file.exists(), "imp_* staged file should be deleted on cancel");
        assert!(keep_file.exists(), "non-imp_* file should not be deleted");
        {
            let st = coord.state.lock().unwrap();
            assert!(st.cancelled);
            assert!(st.pending_messages.is_empty());
            assert!(st.pending_media.is_empty());
            assert!(st.pending_session_titles.is_empty());
            assert!(st.drained_message_keys.is_empty());
        }
        let _ = std::fs::remove_dir_all(&tmp_dir);

        // Verify PendingMsgBuffers enforces 128 MiB cap and prunes empty queue keys on take_next.
        let mut bufs = PendingMsgBuffers::default();
        bufs.push_complete("m1".to_owned(), vec![7u8; 1024]).unwrap();
        assert_eq!(bufs.total_bytes, 1024);
        assert!(bufs.queues.contains_key("m1"));
        let taken = bufs.take_next("m1").unwrap();
        assert_eq!(taken.len(), 1024);
        assert_eq!(bufs.total_bytes, 0);
        assert!(
            !bufs.queues.contains_key("m1"),
            "empty queue entry must be removed from map"
        );

        let sixteen_mb = vec![0u8; MAX_MSG_LIST_BYTES];
        for i in 0..8 {
            bufs.push_complete(format!("chunk_{i}"), sixteen_mb.clone())
                .unwrap();
        }
        assert_eq!(bufs.total_bytes, MAX_QUEUED_MSG_LIST_TOTAL_BYTES);
        assert!(
            bufs.push_complete("overflow".to_owned(), vec![1u8; 1])
                .is_err(),
            "exceeding 128 MiB queued total must error"
        );
    }
}
