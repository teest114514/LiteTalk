use crate::{Active, Desktop};
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, future::Future, sync::Arc, time::Duration};
use tauri::{ipc::Channel, State};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};
use tokio_util::{io::ReaderStream, sync::CancellationToken};

const STREAM_CHUNK_BYTES: usize = 256 * 1024;
const UPLOAD_CHUNK_BYTES: usize = 256 * 1024;
const FRAME_DATA: u8 = 0;
const FRAME_END: u8 = 1;
const FRAME_ERROR: u8 = 2;

fn data_frame(part: &[u8]) -> tauri::ipc::InvokeResponseBody {
    let mut frame = Vec::with_capacity(1 + part.len());
    frame.push(FRAME_DATA);
    frame.extend_from_slice(part);
    tauri::ipc::InvokeResponseBody::Raw(frame)
}

fn control_frame(tag: u8) -> tauri::ipc::InvokeResponseBody {
    tauri::ipc::InvokeResponseBody::Raw(vec![tag])
}

pub struct Control {
    pub cancel: CancellationToken,
    pub credits: std::sync::Arc<tokio::sync::Semaphore>,
}
pub struct Upload {
    pub temp: tempfile::NamedTempFile,
    pub file: tokio::fs::File,
    length: usize,
}
#[derive(Serialize)]
pub struct Head {
    status: u16,
    headers: BTreeMap<String, String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub id: String,
    pub connection_id: String,
    pub path: String,
    pub method: String,
    pub headers: BTreeMap<String, String>,
    pub body: bool,
}
fn forward_headers(
    mut builder: reqwest::RequestBuilder,
    headers: &BTreeMap<String, String>,
) -> reqwest::RequestBuilder {
    for (name, value) in headers {
        if [
            "content-type",
            "range",
            "if-match",
            "if-none-match",
            "idempotency-key",
            "accept",
        ]
        .contains(&name.to_ascii_lowercase().as_str())
        {
            builder = builder.header(name, value);
        }
    }
    builder
}
fn request_builder(
    active: &Active,
    request: &Request,
    url: reqwest::Url,
) -> reqwest::RequestBuilder {
    let builder = active
        .http
        .request(
            reqwest::Method::from_bytes(request.method.as_bytes()).unwrap(),
            url,
        )
        .bearer_auth(active.key.as_str());
    forward_headers(builder, &request.headers)
}
fn is_retryable_transport_error(error: &reqwest::Error) -> bool {
    !(error.is_timeout() || error.is_builder() || error.is_redirect())
        && (error.is_connect() || error.is_request() || error.is_body())
}
async fn send_request(
    builder: reqwest::RequestBuilder,
    active: Arc<Active>,
    request: &Request,
    url: reqwest::Url,
    cancel: &CancellationToken,
    refresh_local: impl Future<Output = Result<Arc<Active>>>,
) -> Result<reqwest::Response, String> {
    const UNREACHABLE: &str = "Cannot reach the hub; check its connection and certificate";
    let result = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err("Request cancelled".into()),
        response = builder.send() => response,
    };
    match result {
        Ok(response) => return Ok(response),
        Err(error)
            if matches!(request.method.as_str(), "GET" | "HEAD")
                && !request.body
                && is_retryable_transport_error(&error) => {}
        Err(_) => return Err(UNREACHABLE.into()),
    }
    if cancel.is_cancelled() {
        return Err("Request cancelled".into());
    }
    let refreshed = if active.connection.local {
        // Never send the saved bearer key to a loopback listener after a
        // failed recovery: another process might now hold the port.
        refresh_local.await.map_err(|_| UNREACHABLE.to_string())?
    } else {
        active.clone()
    };
    if refreshed.connection.id != active.connection.id
        || refreshed.connection.endpoint != active.connection.endpoint
        || refreshed.connection.server_id != active.connection.server_id
    {
        return Err("Reconnect to the selected hub".into());
    }
    tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err("Request cancelled".into()),
        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
    }
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err("Request cancelled".into()),
        response = request_builder(&refreshed, request, url).send() => {
            response.map_err(|_| UNREACHABLE.to_string())
        }
    }
}
fn request_id(id: &str) -> Result<()> {
    uuid::Uuid::parse_str(id)?;
    Ok(())
}
fn request_path(path: &str) -> Result<()> {
    if !path.starts_with("/v1/") && path != "/health" {
        bail!("Only hub API requests are allowed");
    }
    if path.contains(['\\', '#', '\r', '\n']) || path.len() > 16384 {
        bail!("Invalid API path");
    }
    let decoded = path
        .split('?')
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if decoded.split('/').any(|part| part == "." || part == "..")
        || decoded.contains("%2e")
        || decoded.contains("%2f")
        || decoded.contains("%5c")
    {
        bail!("Invalid API path");
    }
    Ok(())
}
#[tauri::command]
pub async fn http_body_begin(state: State<'_, Desktop>, id: String) -> Result<(), String> {
    request_id(&id).map_err(|_| "Invalid request identity")?;
    let mut uploads = state.uploads.lock().await;
    if uploads.len() >= 8 || uploads.contains_key(&id) {
        return Err("Too many active uploads".into());
    }
    let directory = state.data.parent().unwrap().join("transfers");
    wechat_platform::private_dir(&directory).map_err(|_| "Cannot create the transfer folder")?;
    let temp = wechat_platform::private_tempfile_in(&directory, ".upload-")
        .map_err(|_| "Cannot prepare upload")?;
    let file = tokio::fs::File::from_std(
        temp.as_file()
            .try_clone()
            .map_err(|_| "Cannot prepare upload")?,
    );
    uploads.insert(
        id,
        Upload {
            temp,
            file,
            length: 0,
        },
    );
    Ok(())
}
#[tauri::command]
pub async fn http_body_chunk(
    state: State<'_, Desktop>,
    request: tauri::ipc::Request<'_>,
) -> Result<(), String> {
    let id = request
        .headers()
        .get("x-upload-id")
        .and_then(|value| value.to_str().ok())
        .ok_or("Invalid request identity")?;
    request_id(id).map_err(|_| "Invalid request identity")?;
    let bytes = match request.body() {
        tauri::ipc::InvokeBody::Raw(bytes) => bytes.as_slice(),
        tauri::ipc::InvokeBody::Json(_) => return Err("Binary upload chunk is required".into()),
    };
    if bytes.len() > UPLOAD_CHUNK_BYTES {
        return Err("Upload chunk is too large".into());
    }
    let mut uploads = state.uploads.lock().await;
    let upload = uploads.get_mut(id).ok_or("Upload was cancelled")?;
    if upload.length + bytes.len() > 513 * 1024 * 1024 {
        return Err("Upload is too large".into());
    }
    upload
        .file
        .write_all(bytes)
        .await
        .map_err(|_| "Cannot store upload")?;
    upload.length += bytes.len();
    Ok(())
}
#[tauri::command]
pub async fn http_cancel(state: State<'_, Desktop>, id: String) -> Result<(), String> {
    state.uploads.lock().await.remove(&id);
    if let Some(control) = state.requests.lock().await.remove(&id) {
        control.cancel.cancel();
    }
    Ok(())
}
#[tauri::command]
pub async fn http_ack(state: State<'_, Desktop>, id: String) -> Result<(), String> {
    if let Some(control) = state.requests.lock().await.get(&id) {
        if control.credits.available_permits() < 8 {
            control.credits.add_permits(1);
        }
    }
    Ok(())
}
#[tauri::command]
pub async fn http_request(
    state: State<'_, Desktop>,
    request: Request,
    channel: Channel<tauri::ipc::InvokeResponseBody>,
) -> Result<Head, String> {
    request_id(&request.id).map_err(|_| "Invalid request identity")?;
    request_path(&request.path).map_err(|_| "Invalid API path")?;
    if !matches!(
        request.method.as_str(),
        "GET" | "POST" | "PUT" | "PATCH" | "DELETE" | "HEAD"
    ) {
        return Err("Invalid API method".into());
    }
    let active = {
        let inner = state.inner.lock().await;
        inner
            .active
            .clone()
            .filter(|active| active.connection.id == request.connection_id)
            .ok_or("Reconnect to the selected hub")?
    };
    let base =
        crate::config::endpoint(&active.connection.endpoint).map_err(|_| "Invalid hub address")?;
    let url = base.join(&request.path).map_err(|_| "Invalid API path")?;
    if url.origin() != base.origin() {
        return Err("Invalid API origin".into());
    }
    let mut builder = request_builder(&active, &request, url.clone());
    let mut uploaded = state.uploads.lock().await.remove(&request.id);
    if request.body {
        let upload = uploaded.as_mut().ok_or("Upload was cancelled")?;
        upload
            .file
            .flush()
            .await
            .map_err(|_| "Cannot prepare upload")?;
        upload
            .file
            .rewind()
            .await
            .map_err(|_| "Cannot prepare upload")?;
        let file = upload
            .file
            .try_clone()
            .await
            .map_err(|_| "Cannot prepare upload")?;
        builder = builder.body(reqwest::Body::wrap_stream(ReaderStream::new(file)));
    } else if uploaded.is_some() {
        return Err("Unexpected request body".into());
    }
    let cancel = CancellationToken::new();
    let credits = std::sync::Arc::new(tokio::sync::Semaphore::new(8));
    {
        let mut requests = state.requests.lock().await;
        if requests.len() >= 128 || requests.contains_key(&request.id) {
            return Err("Too many active requests".into());
        }
        requests.insert(
            request.id.clone(),
            Control {
                cancel: cancel.clone(),
                credits: credits.clone(),
            },
        );
    }
    let response = send_request(
        builder,
        active,
        &request,
        url,
        &cancel,
        state.ensure_local_hub_running(),
    )
    .await;
    let mut response = match response {
        Ok(value) => value,
        Err(error) => {
            state.requests.lock().await.remove(&request.id);
            return Err(error);
        }
    };
    let head = Head {
        status: response.status().as_u16(),
        headers: response
            .headers()
            .iter()
            .filter_map(|(name, value)| {
                value
                    .to_str()
                    .ok()
                    .map(|value| (name.to_string(), value.to_string()))
            })
            .collect(),
    };
    let requests = state.requests.clone();
    tokio::spawn(async move {
        // Keep the upload file until the HTTP request finishes on every platform.
        let _upload_guard = uploaded.take().map(|upload| upload.temp);
        loop {
            let next = tokio::select! { _ = cancel.cancelled() => break, chunk = response.chunk() => chunk };
            match next {
                Ok(Some(bytes)) => {
                    for part in bytes.chunks(STREAM_CHUNK_BYTES) {
                        let permit = tokio::select! { _ = cancel.cancelled() => break, permit = credits.acquire() => permit };
                        let Ok(permit) = permit else {
                            break;
                        };
                        permit.forget();
                        if channel.send(data_frame(part)).is_err() {
                            cancel.cancel();
                            break;
                        }
                    }
                }
                Ok(None) => {
                    let _ = channel.send(control_frame(FRAME_END));
                    break;
                }
                Err(_) => {
                    let _ = channel.send(control_frame(FRAME_ERROR));
                    break;
                }
            }
        }
        requests.lock().await.remove(&request.id);
    });
    Ok(head)
}
#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::net::{TcpListener, TcpStream};

    #[test]
    fn data_frames_prefix_the_binary_payload() {
        let tauri::ipc::InvokeResponseBody::Raw(bytes) = data_frame(&[0, 128, 255]) else {
            panic!("expected a raw data frame");
        };
        assert_eq!(bytes, [0, 0, 128, 255]);
    }

    #[test]
    fn control_frames_contain_only_their_tag() {
        for (tag, expected) in [(FRAME_END, [1]), (FRAME_ERROR, [2])] {
            let tauri::ipc::InvokeResponseBody::Raw(bytes) = control_frame(tag) else {
                panic!("expected a raw control frame");
            };
            assert_eq!(bytes, expected);
        }
    }

    async fn read_request_headers(socket: TcpStream, method: &str) -> TcpStream {
        let mut socket = BufReader::new(socket);
        let mut line = String::new();
        socket.read_line(&mut line).await.unwrap();
        assert_eq!(line.split_whitespace().next(), Some(method));
        loop {
            line.clear();
            assert_ne!(socket.read_line(&mut line).await.unwrap(), 0);
            if line == "\r\n" {
                return socket.into_inner();
            }
        }
    }

    #[tokio::test]
    async fn disconnected_socket_is_retried_only_for_bodyless_reads() {
        for (method, body, retry) in [
            ("GET", false, true),
            ("HEAD", false, true),
            ("POST", false, false),
            ("GET", true, false),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let endpoint = format!("http://{}", listener.local_addr().unwrap());
            let server = tokio::spawn(async move {
                let (first, _) = listener.accept().await.unwrap();
                // Wait until the first send is on the wire, then close
                // without sending any HTTP response bytes.
                drop(read_request_headers(first, method).await);
                let Ok(second) =
                    tokio::time::timeout(Duration::from_secs(2), listener.accept()).await
                else {
                    return false;
                };
                let mut second = read_request_headers(second.unwrap().0, method).await;
                second
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    .await
                    .unwrap();
                second.shutdown().await.unwrap();
                true
            });
            let connection = crate::config::Connection {
                id: "fixture".into(),
                name: "Fixture hub".into(),
                endpoint,
                local: false,
                server_id: None,
                certificate: None,
            };
            let url = reqwest::Url::parse(&connection.endpoint).unwrap();
            let active = Arc::new(Active {
                http: crate::hub::http(&connection).unwrap(),
                connection,
                key: zeroize::Zeroizing::new("fixture-key".into()),
            });
            let request = Request {
                id: uuid::Uuid::new_v4().to_string(),
                connection_id: active.connection.id.clone(),
                path: "/".into(),
                method: method.into(),
                headers: BTreeMap::new(),
                body,
            };
            let mut builder = request_builder(&active, &request, url.clone());
            if body {
                builder = builder.body("fixture");
            }
            let response = tokio::time::timeout(
                Duration::from_secs(5),
                send_request(
                    builder,
                    active,
                    &request,
                    url,
                    &CancellationToken::new(),
                    async { panic!("remote requests must not restart the local hub") },
                ),
            )
            .await
            .unwrap();
            if retry {
                let response = response.unwrap_or_else(|error| panic!("{method}: {error}"));
                assert_eq!(response.status(), reqwest::StatusCode::OK);
            } else {
                assert!(response.is_err());
            }
            assert_eq!(server.await.unwrap(), retry, "{method}, body={body}");
        }
    }

    #[test]
    fn conditional_sticker_mutations_keep_revision_and_native_credentials() {
        for method in [reqwest::Method::PATCH, reqwest::Method::DELETE] {
            for name in ["if-match", "If-Match"] {
                let revision = format!("\"{}\"", "a".repeat(64));
                let headers = BTreeMap::from([
                    (name.into(), revision.clone()),
                    ("Idempotency-Key".into(), "saved-intent".into()),
                    ("Authorization".into(), "Bearer webview-placeholder".into()),
                    ("Host".into(), "untrusted.example".into()),
                ]);
                let request = forward_headers(
                    reqwest::Client::new()
                        .request(
                            method.clone(),
                            "http://127.0.0.1/v1/accounts/a/custom-stickers/s",
                        )
                        .bearer_auth("native-key"),
                    &headers,
                )
                .build()
                .unwrap();
                assert_eq!(request.headers()["if-match"], revision);
                assert_eq!(request.headers()["idempotency-key"], "saved-intent");
                assert_eq!(request.headers()["authorization"], "Bearer native-key");
                assert!(!request.headers().contains_key("host"));
            }
        }
    }
    #[test]
    fn paths_cannot_escape_to_another_origin_or_resource() {
        for value in [
            "https://other/v1/status",
            "//other/v1/status",
            "/v1/../secret",
            "/v1/%2e%2e/secret",
            "/v1/../../health",
            "/v1/a\\b",
            "/secrets",
        ] {
            assert!(request_path(value).is_err());
        }
        for value in [
            "/v1/status",
            "/v1/accounts/a/events/stream?after=0",
            "/health",
        ] {
            assert!(request_path(value).is_ok());
        }
    }
}
