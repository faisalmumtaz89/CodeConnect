//! Minor 93. One sandbox listener, with the device-supplied traffic headers used
//! only for HTTPS and the sandbox secret checked separately on every request.
use crate::{git::package, secret::hex};
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use bytes::Bytes;
use futures_util::{stream, TryStreamExt};
use http::{Request, Response};
use http_body_util::{combinators::UnsyncBoxBody, BodyExt, Full, Limited, StreamBody};
use hyper::body::{Frame, Incoming};
use hyper_util::rt::{TokioExecutor, TokioIo};
pub(crate) use package::{Baseline, Landing};
use ring::digest::{digest, SHA256};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    task::spawn_blocking,
};

const PART: usize = 16 * 1024 * 1024;
const AUTH: &str = "x-codeconnect-transfer";
type Body = UnsyncBoxBody<Bytes, io::Error>;

#[derive(Serialize, Deserialize)]
struct Package {
    path: PathBuf,
    manifest: Vec<u8>,
    hashes: Vec<String>,
}

fn hash(data: &[u8]) -> String {
    hex(digest(&SHA256, data).as_ref())
}

fn folder(id: &str) -> Result<PathBuf> {
    ensure!(
        !id.is_empty()
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'),
        "Invalid transfer id"
    );
    let dir = protocol::root_dir().join("transfers").join(id);
    fs::create_dir_all(&dir)?;
    Ok(dir)
}

fn part(dir: &Path, key: &str) -> Result<PathBuf> {
    ensure!(
        key.len() == 64 && key.bytes().all(|b| b.is_ascii_hexdigit()),
        "Invalid part digest"
    );
    Ok(dir.join(key))
}
fn full(b: impl Into<Bytes>) -> Response<Body> {
    Response::new(Full::new(b.into()).map_err(|e| match e {}).boxed_unsync())
}
fn assemble(dir: &Path, p: Package) -> Result<()> {
    let tmp = tempfile::tempdir_in(dir)?;
    fs::write(tmp.path().join("manifest"), p.manifest)?;
    let mut file = fs::File::create(tmp.path().join("bundle"))?;
    for key in p.hashes {
        let data = fs::read(part(dir, &key)?)?;
        ensure!(hash(&data) == key, "Damaged transfer part");
        file.write_all(&data)?;
    }
    package::install(&p.path, tmp.path())
}

async fn endpoint(
    req: Request<Incoming>,
    secret: &str,
    daemon: Option<&crate::state::Daemon>,
) -> Result<Response<Body>> {
    if !req
        .headers()
        .get(AUTH)
        .is_some_and(|given| crate::state::constant_time_eq(given.as_bytes(), secret.as_bytes()))
    {
        let mut denied = full("Incorrect sandbox secret");
        *denied.status_mut() = http::StatusCode::FORBIDDEN;
        return Ok(denied);
    }
    let (head, body) = req.into_parts();
    let route: Vec<_> = head.uri.path().split('/').collect();
    ensure!(
        head.method == http::Method::POST && route.len() >= 4 && route[..2] == ["", "transfer"],
        "Unknown transfer request"
    );
    let dir = folder(route[2])?;
    if let Some(daemon) = daemon {
        daemon.timer.lock().unwrap().touch();
    }
    let data = Limited::new(body, PART)
        .collect()
        .await
        .map_err(|_| anyhow::anyhow!("Incomplete or oversized transfer part"))?
        .to_bytes();
    match &route[3..] {
        ["has", key] => {
            let file = part(&dir, key)?;
            let valid = tokio::fs::read(file).await.is_ok_and(|v| hash(&v) == *key);
            return Ok(full(if valid { "yes" } else { "no" }));
        }
        ["put", key] => {
            ensure!(hash(&data) == *key, "Damaged transfer part");
            let file = part(&dir, key)?;
            spawn_blocking(move || -> Result<()> {
                let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
                tmp.write_all(&data)?;
                tmp.persist(file)?;
                Ok(())
            })
            .await??;
        }
        ["install"] | ["install", _] => {
            let p: Package = serde_json::from_slice(&data)?;
            let mut workspace = None;
            if let Some(&uid) = route.get(4) {
                let daemon = daemon.context("A workspace needs a sandbox.")?;
                let gate = daemon.move_gate(uid).await.lock_owned().await;
                let cwd = p.path.to_str().context("Invalid path")?.to_owned();
                ensure!(
                    daemon.sandbox.get().is_some_and(|s| s.session_uid == uid)
                        && daemon.store.place(uid)?.is_none(),
                    "Wrong sandbox for this workspace."
                );
                if let Some(saved) = daemon.store.workspace_cwd(uid)? {
                    ensure!(saved == cwd, "This sandbox already has a workspace.");
                }
                workspace = Some((uid, daemon, cwd, gate));
            }
            spawn_blocking(move || assemble(&dir, p)).await??;
            if let Some((uid, daemon, cwd, _gate)) = workspace {
                daemon.store.write().execute(
                    "INSERT OR IGNORE INTO sandbox_workspaces VALUES (?1, ?2)",
                    [uid, &cwd],
                )?;
                return Ok(full(uid.to_owned()));
            }
        }
        ["attachment"] => {
            let uid = route[2];
            let daemon = daemon.context("Missing sandbox")?;
            ensure!(daemon.workspace_cwd(uid)?.is_some(), "Wrong workspace");
            let (id, name, bytes): (String, String, String) = serde_json::from_slice(&data)?;
            use crate::uploads::is_component;
            ensure!(is_component(&id) && is_component(&name), "Invalid upload");
            let dir = crate::uploads::session_folder(&crate::uploads::root(), uid)?
                .join(format!("remote-{id}"));
            protocol::fsperm::private_dir(&dir)?;
            let mut file = tempfile::NamedTempFile::new_in(&dir)?;
            file.write_all(&STANDARD.decode(bytes)?)?;
            let path = dir.join(name);
            file.persist(&path)?;
            return Ok(full(path.to_string_lossy().into_owned()));
        }
        ["prepare"] => {
            let (path, tip): (PathBuf, String) = serde_json::from_slice(&data)?;
            let bytes = spawn_blocking(move || -> Result<Vec<u8>> {
                let dest = dir.join("return");
                if !dest.exists() {
                    let tmp = tempfile::tempdir_in(&dir)?;
                    let stage = tmp.path().join("stage");
                    package::pack_return(&path, &tip, &stage)?;
                    fs::rename(stage, &dest)?;
                }
                Ok(fs::read(dest.join("manifest"))?)
            })
            .await??;
            return Ok(full(bytes));
        }
        ["git"] => {
            let (cwd, base): (String, Option<protocol::ws::RunGitBase>) =
                serde_json::from_slice(&data)?;
            let facts = crate::git::run_git(&cwd, None, base.as_ref(), Duration::from_secs(20))
                .await
                .map_err(anyhow::Error::msg)?;
            return Ok(full(serde_json::to_vec(&facts)?));
        }
        ["commits"] | ["download"] => {
            let file = if route[3] == "commits" {
                let (cwd, known, head): (PathBuf, String, String) = serde_json::from_slice(&data)?;
                let f = spawn_blocking(move || -> Result<_> {
                    let tmp = tempfile::tempdir_in(dir)?;
                    let dest = tmp.path().join("commits");
                    package::pr_bundle(&cwd, &known, &head, &dest)?;
                    Ok(fs::File::open(dest)?)
                })
                .await??;
                tokio::fs::File::from_std(f)
            } else {
                tokio::fs::File::open(dir.join("return/bundle")).await?
            };
            let size = file.metadata().await?.len();
            let frames = stream::try_unfold(file, |mut file| async move {
                let mut data = vec![0; 128 * 1024];
                let n = file.read(&mut data).await?;
                data.truncate(n);
                Ok::<_, io::Error>((n > 0).then(|| (Frame::data(Bytes::from(data)), file)))
            });
            return Ok(Response::builder()
                .header("content-length", size)
                .body(StreamBody::new(frames).boxed_unsync())?);
        }
        _ => bail!("Unknown transfer request"),
    }
    Ok(full("ok"))
}

pub(crate) async fn serve(
    stream: TcpStream,
    secret: Arc<String>,
    daemon: Option<Arc<crate::state::Daemon>>,
) -> Result<()> {
    let service = hyper::service::service_fn(move |req| {
        let secret = secret.clone();
        let daemon = daemon.clone();
        async move {
            let response = endpoint(req, &secret, daemon.as_deref())
                .await
                .unwrap_or_else(|e| {
                    let mut r = full(format!("{e:#}"));
                    *r.status_mut() = http::StatusCode::BAD_REQUEST;
                    r
                });
            Ok::<_, std::convert::Infallible>(response)
        }
    });
    hyper::server::conn::http1::Builder::new()
        .keep_alive(false)
        .serve_connection(TokioIo::new(stream), service)
        .await?;
    Ok(())
}

/// A sandbox's transfer endpoint, as the move that sends a session's code there holds it in memory
/// ([`crate::moves`]).
pub(crate) struct Remote {
    pub address: String,
    pub headers: BTreeMap<String, String>,
    pub secret: String,
}
type Client = hyper_util::client::legacy::Client<
    hyper_rustls::HttpsConnector<hyper_util::client::legacy::connect::HttpConnector>,
    Full<Bytes>,
>;
fn client() -> Result<Client> {
    let connector = hyper_rustls::HttpsConnectorBuilder::new().with_native_roots()?;
    // A test's sandbox listens on loopback without TLS.
    #[cfg(test)]
    let connector = connector.https_or_http();
    #[cfg(not(test))]
    let connector = connector.https_only();
    let connector = connector.enable_http1().build();
    Ok(hyper_util::client::legacy::Client::builder(TokioExecutor::new()).build(connector))
}

impl Remote {
    pub(crate) async fn attach(&self, uid: &str, path: &Path) -> Result<PathBuf> {
        let name = path.file_name().context("Missing name")?.to_string_lossy();
        let parent = path.parent().context("Missing upload")?;
        let id = parent.file_name().context("Missing id")?.to_string_lossy();
        let data = STANDARD.encode(tokio::fs::read(path).await?);
        let body = serde_json::to_vec(&(id, name, data))?;
        let c = client()?;
        let send = async { limited(self.request(&c, uid, "attachment", body.into()).await?).await };
        let path = tokio::time::timeout(Duration::from_secs(60), send)
            .await
            .context("The sandbox did not answer.")??;
        Ok(PathBuf::from(std::str::from_utf8(&path)?))
    }
    async fn request(&self, c: &Client, id: &str, action: &str, data: Bytes) -> Result<Incoming> {
        let mut req = Request::post(format!(
            "{}/transfer/{id}/{action}",
            self.address.trim_end_matches('/')
        ));
        for (key, value) in &self.headers {
            req = req.header(key, value);
        }
        let response = c
            .request(
                req.header(AUTH, &self.secret)
                    .header(http::header::CONTENT_LENGTH, data.len())
                    .body(Full::new(data))?,
            )
            .await?;
        if !response.status().is_success() {
            let status = response.status();
            let bytes = limited(response.into_body()).await?;
            bail!(
                "Transfer refused ({status}): {}",
                String::from_utf8_lossy(&bytes)
            )
        }
        Ok(response.into_body())
    }
    async fn upload(&self, c: &Client, id: &str, data: Bytes) -> Result<String> {
        let key = hash(&data);
        for attempt in 0..3 {
            let result = tokio::time::timeout(Duration::from_secs(330), async {
                let found = self
                    .request(c, id, &format!("has/{key}"), Bytes::new())
                    .await?;
                if limited(found).await? != "yes" {
                    let ack = self
                        .request(c, id, &format!("put/{key}"), data.clone())
                        .await?;
                    ensure!(
                        limited(ack).await? == "ok",
                        "Missing transfer acknowledgement"
                    );
                }
                Ok::<_, anyhow::Error>(())
            })
            .await;
            if matches!(result, Ok(Ok(()))) {
                break;
            }
            if attempt == 2 {
                result??;
            }
        }
        Ok(key)
    }

    pub(crate) async fn send(
        &self,
        id: &str,
        home: &Path,
        sandbox: &Path,
        workspace: Option<&str>,
    ) -> Result<Baseline> {
        let dir = folder(id)?;
        let (home, sandbox) = (home.to_owned(), sandbox.to_owned());
        let (baseline, temp) = spawn_blocking(move || -> Result<_> {
            let temp = tempfile::tempdir_in(dir)?;
            let b = package::send(&home, &sandbox, &temp.path().join("out"))?;
            Ok((b, temp))
        })
        .await??;
        let src = temp.path().join("out");
        let file = tokio::fs::File::open(src.join("bundle")).await?;
        let c = client()?;
        let parts = stream::try_unfold(file, |mut file| async move {
            let mut data = Vec::with_capacity(PART);
            (&mut file).take(PART as u64).read_to_end(&mut data).await?;
            Ok::<_, anyhow::Error>((!data.is_empty()).then(|| (Bytes::from(data), file)))
        });
        let hashes = parts
            .map_ok(|data| self.upload(&c, id, data))
            .try_buffered(4)
            .try_collect()
            .await?;
        let p = Package {
            path: baseline.sandbox.clone(),
            manifest: fs::read(src.join("manifest"))?,
            hashes,
        };
        let install = workspace.map_or_else(|| "install".into(), |uid| format!("install/{uid}"));
        let ack = self
            .request(&c, id, &install, serde_json::to_vec(&p)?.into())
            .await?;
        ensure!(
            limited(ack).await? == workspace.unwrap_or("ok"),
            "Sandbox did not confirm the checkout."
        );
        Ok(baseline)
    }

    /// Read the sandbox's repository facts. Only an action that can push imports commits.
    pub(crate) async fn github(
        &self,
        baseline: &Baseline,
        started: Option<&protocol::ws::RunGitBase>,
        reference: Option<&str>,
    ) -> Result<protocol::ws::RunGit> {
        let c = client()?;
        let data = serde_json::to_vec(&(&baseline.sandbox, started))?;
        let facts: protocol::ws::RunGit = serde_json::from_slice(
            &limited(self.request(&c, "github", "git", data.into()).await?).await?,
        )?;
        let (Some(reference), Some(head)) = (reference, facts.head_oid.as_ref()) else {
            return Ok(facts);
        };
        let dir = baseline.home.clone();
        let name = reference.to_owned();
        let known = spawn_blocking(move || package::pr_tip(&dir, &name))
            .await?
            .unwrap_or_else(|| baseline.tip.clone());
        let tmp = tempfile::tempdir()?;
        let mut bundle = None;
        if known != *head {
            let data = serde_json::to_vec(&(&baseline.sandbox, &known, head))?;
            let mut body = self.request(&c, "github", "commits", data.into()).await?;
            let path = tmp.path().join("commits");
            let mut file = tokio::fs::File::create(&path).await?;
            while let Some(frame) = body.frame().await {
                if let Ok(bytes) = frame?.into_data() {
                    file.write_all(&bytes).await?;
                }
            }
            file.flush().await?;
            bundle = Some(path);
        }
        let (dir, reference, head) = (baseline.home.clone(), reference.to_owned(), head.clone());
        spawn_blocking(move || package::import_pr(&dir, bundle.as_deref(), &head, &reference))
            .await??;
        Ok(facts)
    }
    pub(crate) async fn receive(
        &self,
        uid: &str,
        move_id: &str,
        baseline: &Baseline,
    ) -> Result<Landing> {
        let id = &format!("{uid}-{move_id}");
        let dir = folder(id)?;
        let done = dir.join("done");
        if done.exists() {
            return Ok(serde_json::from_slice(&fs::read(done)?)?);
        }
        let src = dir.join("in");
        if !src.exists() {
            let tmp = tempfile::tempdir_in(&dir)?;
            let c = client()?;
            let data = serde_json::to_vec(&(&baseline.sandbox, &baseline.tip))?;
            let m = limited(self.request(&c, id, "prepare", data.into()).await?).await?;
            fs::write(tmp.path().join("manifest"), m)?;
            let mut body = self.request(&c, id, "download", Bytes::new()).await?;
            let mut file = tokio::fs::File::create(tmp.path().join("bundle")).await?;
            while let Some(frame) = body.frame().await {
                if let Ok(bytes) = frame?.into_data() {
                    file.write_all(&bytes).await?;
                }
            }
            file.flush().await?;
            fs::rename(tmp.path(), &src)?;
        }
        let baseline = baseline.clone();
        spawn_blocking(move || {
            let landing = package::land(&baseline, &src)?;
            fs::write(dir.join("pending"), serde_json::to_vec(&landing)?)?;
            fs::rename(dir.join("pending"), done)?;
            fs::remove_dir_all(src)?;
            Ok(landing)
        })
        .await?
    }
}
async fn limited(body: Incoming) -> Result<Bytes> {
    Ok(Limited::new(body, PART)
        .collect()
        .await
        .map_err(|_| anyhow::anyhow!("Incomplete transfer response"))?
        .to_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn transfer_authentication_and_resumption() -> Result<()> {
        let id = crate::secret::device_id()?;
        let digest = hash(b"chunk");
        let call = |key: &'static str, action: &'static str, data: &'static str| {
            let route = format!("/transfer/{id}/{action}/{digest}");
            async move {
                let listener = TcpListener::bind("127.0.0.1:0").await?;
                let address = listener.local_addr()?;
                let server = tokio::spawn(async move {
                    serve(listener.accept().await?.0, Arc::new("right".into()), None).await
                });
                let mut stream = TcpStream::connect(address).await?;
                let request=format!("POST {route} HTTP/1.1\r\nHost: localhost\r\n{AUTH}: {key}\r\nContent-Length: {}\r\n\r\n{data}",data.len());
                stream.write_all(request.as_bytes()).await?;
                let mut response = String::new();
                stream.read_to_string(&mut response).await?;
                server.await??;
                Ok::<_, anyhow::Error>(response)
            }
        };
        assert!(call("wrong", "put", "chunk")
            .await?
            .starts_with("HTTP/1.1 403"));
        assert!(call("right", "put", "broken")
            .await?
            .starts_with("HTTP/1.1 400"));
        assert!(call("right", "has", "").await?.ends_with("no"));
        assert!(call("right", "put", "chunk").await?.ends_with("ok"));
        assert!(call("right", "has", "").await?.ends_with("yes"));
        fs::write(part(&folder(&id)?, &digest)?, b"broken")?;
        assert!(call("right", "has", "").await?.ends_with("no"));
        fs::remove_dir_all(folder(&id)?)?;
        Ok(())
    }
}
