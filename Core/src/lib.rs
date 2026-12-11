//! SFTP over SSH over iroh, for the iOS app. Only post-quantum SSH algorithms are offered.

use std::{
    borrow::Cow,
    future::Future,
    str::FromStr,
    sync::{Arc, LazyLock, Mutex},
    time::Duration,
};

use futures::{StreamExt, TryStreamExt, stream};
use iroh::{
    Endpoint, EndpointId, RelayConfig, RelayMap, RelayMode, RelayUrl, TransportAddr,
    endpoint::{Connection, QuicTransportConfig, VarInt, presets},
};
use russh::{
    Preferred, cipher, client, kex,
    keys::{Algorithm, PrivateKey, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate, ssh_key::LineEnding},
};
use russh_sftp::{
    client::{RawSftpSession, error::Error as SftpErr},
    protocol::{FileAttributes, OpenFlags, SftpHandle, StatusCode},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

uniffi::setup_scaffolding!();

const ALPN: &[u8] = b"/iroh/ssh";
const KEY: Algorithm = Algorithm::MlDsa44Ed25519;
const CHUNK: u32 = 32 * 1024;
const IN_FLIGHT: usize = 64;

static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
});

/// Runs on our tokio runtime, whatever executor awaits the result.
async fn spawn<T: Send + 'static>(
    f: impl Future<Output = Result<T, SftpError>> + Send + 'static,
) -> Result<T, SftpError> {
    RUNTIME
        .spawn(f)
        .await
        .map_err(|e| SftpError::Connection { message: e.to_string() })?
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum SftpError {
    #[error("{message}")]
    NoSuchFile { message: String },
    #[error("{message}")]
    PermissionDenied { message: String },
    /// Any other error the server reports.
    #[error("{message}")]
    Failure { message: String },
    /// The connection failed or dropped.
    #[error("{message}")]
    Connection { message: String },
}

fn conn_err(e: impl std::fmt::Display) -> SftpError {
    SftpError::Connection { message: e.to_string() }
}

impl From<SftpErr> for SftpError {
    fn from(e: SftpErr) -> Self {
        match e {
            SftpErr::Status(s) => {
                let message = if s.error_message.is_empty() {
                    s.status_code.to_string()
                } else {
                    s.error_message
                };
                match s.status_code {
                    StatusCode::NoSuchFile => SftpError::NoSuchFile { message },
                    StatusCode::PermissionDenied => SftpError::PermissionDenied { message },
                    _ => SftpError::Failure { message },
                }
            }
            e => conn_err(e),
        }
    }
}

fn is_eof(e: &SftpErr) -> bool {
    matches!(e, SftpErr::Status(s) if s.status_code == StatusCode::Eof)
}

/// A new `ssh-mldsa44-ed25519` private key, in OpenSSH format.
#[uniffi::export]
pub fn generate_ssh_key() -> Result<String, SftpError> {
    let key = PrivateKey::random(&mut rand::rng(), KEY).map_err(conn_err)?;
    Ok(key.to_openssh(LineEnding::LF).map_err(conn_err)?.to_string())
}

/// The public key in authorized_keys format.
#[uniffi::export]
pub fn ssh_public_key(private_key: String, comment: String) -> Result<String, SftpError> {
    let mut key = PrivateKey::from_openssh(&private_key)
        .map_err(conn_err)?
        .public_key()
        .clone();
    key.set_comment(comment);
    key.to_openssh().map_err(conn_err)
}

#[derive(uniffi::Record)]
pub struct SessionConfig {
    pub endpoint_id: String,
    /// Replace the default relays when not empty.
    pub relays: Vec<String>,
    pub relay_token: String,
    pub user: String,
    pub private_key: String,
    /// The pinned host key; any key is trusted when not set.
    pub host_key: Option<String>,
}

#[derive(uniffi::Record)]
pub struct Attrs {
    pub size: Option<u64>,
    pub permissions: Option<u32>,
    /// Seconds since 1970.
    pub mtime: Option<u32>,
    pub is_dir: bool,
    pub is_link: bool,
}

impl From<&FileAttributes> for Attrs {
    fn from(a: &FileAttributes) -> Self {
        let kind = a.permissions.unwrap_or(0) & 0o170000;
        Attrs {
            size: a.size,
            permissions: a.permissions,
            mtime: a.mtime,
            is_dir: kind == 0o040000,
            is_link: kind == 0o120000,
        }
    }
}

#[derive(uniffi::Record)]
pub struct Entry {
    pub name: String,
    pub attrs: Attrs,
}

/// A network path to the server, as iroh sees it.
#[derive(uniffi::Record)]
pub struct NetPath {
    pub selected: bool,
    pub direct: bool,
    pub addr: String,
    pub rtt_ms: u64,
}

struct Client {
    pinned: Option<String>,
    seen: Arc<Mutex<Option<String>>>,
}

impl client::Handler for Client {
    type Error = russh::Error;

    async fn check_server_key(&mut self, key: &PublicKeyOrCertificate) -> Result<bool, Self::Error> {
        let PublicKeyOrCertificate::PublicKey { key, .. } = key else {
            return Ok(false);
        };
        let key = openssh(key);
        let ok = self.pinned.as_ref().is_none_or(|p| *p == key);
        *self.seen.lock().unwrap() = Some(key);
        Ok(ok)
    }
}

fn openssh(key: &PublicKey) -> String {
    let mut key = key.clone();
    key.set_comment("");
    key.to_openssh().unwrap_or_default()
}

#[derive(uniffi::Object)]
pub struct Session {
    endpoint: Endpoint,
    conn: Connection,
    ssh: client::Handle<Client>,
    sftp: RawSftpSession,
    posix_rename: bool,
    host_key: String,
}

#[uniffi::export]
impl Session {
    #[uniffi::constructor]
    pub async fn connect(config: SessionConfig) -> Result<Arc<Self>, SftpError> {
        spawn(connect(config)).await.map(Arc::new)
    }

    /// The server's host key, in authorized_keys format.
    pub fn host_key(&self) -> String {
        self.host_key.clone()
    }

    pub fn is_active(&self) -> bool {
        !self.ssh.is_closed() && self.conn.close_reason().is_none()
    }

    pub fn paths(&self) -> Vec<NetPath> {
        let mut paths: Vec<NetPath> = self
            .conn
            .paths()
            .iter()
            .map(|p| NetPath {
                selected: p.is_selected(),
                direct: p.is_ip(),
                addr: match p.remote_addr() {
                    TransportAddr::Ip(a) => a.to_string(),
                    TransportAddr::Relay(u) => u.to_string(),
                    a => format!("{a:?}"),
                },
                rtt_ms: p.rtt().as_millis() as u64,
            })
            .collect();
        paths.sort_by_key(|p| !p.selected);
        paths
    }

    pub async fn close(self: Arc<Self>) {
        let _ = spawn(async move {
            let _ = self.sftp.close_session();
            let _ = self.ssh.disconnect(russh::Disconnect::ByApplication, "", "").await;
            self.conn.close(0u32.into(), b"done");
            self.endpoint.close().await;
            Ok(())
        })
        .await;
    }

    pub async fn realpath(self: Arc<Self>, path: String) -> Result<String, SftpError> {
        spawn(async move {
            let path = if path.is_empty() { ".".into() } else { path };
            let name = self.sftp.realpath(path).await?;
            name.files
                .first()
                .map(|f| f.filename.to_string())
                .ok_or_else(|| SftpError::Failure {
                    message: "no path".into(),
                })
        })
        .await
    }

    pub async fn stat(self: Arc<Self>, path: String) -> Result<Attrs, SftpError> {
        spawn(async move { Ok(Attrs::from(&self.sftp.stat(path).await?.attrs)) }).await
    }

    /// The entries of a directory, with symlinks resolved where they can be.
    pub async fn list(self: Arc<Self>, path: String) -> Result<Vec<Entry>, SftpError> {
        spawn(async move {
            let entries = self.read_dir(&path).await?;
            Ok(stream::iter(entries)
                .map(|(name, attrs)| {
                    let s = &self;
                    let path = join(&path, &name);
                    async move {
                        let attrs = match attrs.is_symlink() {
                            true => s.sftp.stat(path).await.map(|a| a.attrs).unwrap_or(attrs),
                            false => attrs,
                        };
                        Entry {
                            name,
                            attrs: Attrs::from(&attrs),
                        }
                    }
                })
                .buffered(IN_FLIGHT)
                .collect()
                .await)
        })
        .await
    }

    pub async fn mkdir(self: Arc<Self>, path: String) -> Result<(), SftpError> {
        spawn(async move { Ok(self.sftp.mkdir(path, FileAttributes::empty()).await.map(drop)?) }).await
    }

    /// Removes a file, or a folder and everything in it.
    pub async fn remove_all(self: Arc<Self>, path: String) -> Result<(), SftpError> {
        spawn(async move { self.remove_tree(path).await }).await
    }

    /// Renames, replacing `to` when the server supports that.
    pub async fn rename(self: Arc<Self>, from: String, to: String) -> Result<(), SftpError> {
        spawn(async move {
            match self.posix_rename {
                true => self.sftp.posix_rename(from, to).await?,
                false => self.sftp.rename(from, to).await?,
            };
            Ok(())
        })
        .await
    }

    /// Downloads to a local file, with many reads in flight. Whatever the local file already holds
    /// is taken as the start of the remote one, so an interrupted download resumes where it stopped.
    pub async fn download(self: Arc<Self>, path: String, local: String) -> Result<(), SftpError> {
        spawn(async move {
            let handle = self
                .sftp
                .open(path, OpenFlags::READ, FileAttributes::empty())
                .await?
                .handle;
            let result = self.download_handle(&handle, &local).await;
            let _ = self.sftp.close(handle).await;
            result
        })
        .await
    }

    /// Uploads a local file, replacing the remote one, with many writes in flight.
    pub async fn upload(self: Arc<Self>, local: String, path: String) -> Result<(), SftpError> {
        spawn(async move {
            let file = tokio::fs::File::open(&local)
                .await
                .map_err(|e| SftpError::Failure { message: e.to_string() })?;
            let flags = OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE;
            let handle = self.sftp.open(path, flags, FileAttributes::empty()).await?.handle;
            let chunks = stream::try_unfold((file, 0u64), |(mut file, offset)| async move {
                let mut buf = vec![0; CHUNK as usize];
                let n = read_full(&mut file, &mut buf).await?;
                buf.truncate(n);
                Ok::<_, SftpError>((n > 0).then_some(((offset, buf), (file, offset + n as u64))))
            });
            let s = &self;
            let h = &handle;
            let result = chunks
                .map_ok(|(offset, buf)| async move { Ok(s.sftp.write(h, offset, buf).await.map(drop)?) })
                .try_buffer_unordered(IN_FLIGHT)
                .try_collect::<()>()
                .await;
            let closed = self.sftp.close(handle).await;
            result?;
            Ok(closed.map(drop)?)
        })
        .await
    }
}

impl Session {
    async fn read_dir(&self, path: &str) -> Result<Vec<(String, FileAttributes)>, SftpError> {
        let handle = self.sftp.opendir(path).await?.handle;
        let mut entries = vec![];
        let result = loop {
            match self.sftp.readdir(&handle).await {
                Ok(name) => entries.extend(
                    name.files
                        .into_iter()
                        .map(|f| (f.filename.to_string(), f.attrs))
                        .filter(|(n, _)| n != "." && n != ".."),
                ),
                Err(e) if is_eof(&e) => break Ok(entries),
                Err(e) => break Err(e.into()),
            }
        };
        let _ = self.sftp.close(handle).await;
        result
    }

    fn remove_tree(&self, path: String) -> std::pin::Pin<Box<dyn Future<Output = Result<(), SftpError>> + Send + '_>> {
        Box::pin(async move {
            if !self.sftp.lstat(&path).await?.attrs.is_dir() {
                return Ok(self.sftp.remove(path).await.map(drop)?);
            }
            for (name, _) in self.read_dir(&path).await? {
                self.remove_tree(join(&path, &name)).await?;
            }
            Ok(self.sftp.rmdir(path).await.map(drop)?)
        })
    }

    async fn download_handle(&self, handle: &SftpHandle, local: &str) -> Result<(), SftpError> {
        let io = |e: std::io::Error| SftpError::Failure { message: e.to_string() };
        let size = self.sftp.fstat(handle).await?.attrs.size.unwrap_or(0);
        let mut file = tokio::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(local)
            .await
            .map_err(io)?;
        let mut start = file.metadata().await.map_err(io)?.len();
        if start > size {
            file.set_len(0).await.map_err(io)?;
            start = 0;
        }
        let mut reads = stream::iter((start..size).step_by(CHUNK as usize))
            .map(|offset| async move { (offset, self.sftp.read(handle, offset, CHUNK).await) })
            .buffered(IN_FLIGHT);
        let mut offset = start;
        while let Some((at, result)) = reads.next().await {
            let mut data = match result {
                Ok(d) => d.data,
                Err(e) if is_eof(&e) => vec![],
                Err(e) => return Err(e.into()),
            };
            // A short read leaves a gap before the next chunk, filled here.
            while (data.len() as u64) < (CHUNK as u64).min(size - at) {
                match self
                    .sftp
                    .read(handle, at + data.len() as u64, CHUNK - data.len() as u32)
                    .await
                {
                    Ok(more) if !more.data.is_empty() => data.extend(more.data),
                    Err(e) if !is_eof(&e) => return Err(e.into()),
                    _ => break,
                }
            }
            if at != offset {
                break; // the file shrank
            }
            offset += data.len() as u64;
            file.write_all(&data)
                .await
                .map_err(|e| SftpError::Failure { message: e.to_string() })?;
        }
        // Whatever was appended since the size was read.
        loop {
            match self.sftp.read(handle, offset, CHUNK).await {
                Ok(d) if !d.data.is_empty() => {
                    offset += d.data.len() as u64;
                    file.write_all(&d.data)
                        .await
                        .map_err(|e| SftpError::Failure { message: e.to_string() })?;
                }
                Err(e) if !is_eof(&e) => return Err(e.into()),
                _ => break,
            }
        }
        file.flush()
            .await
            .map_err(|e| SftpError::Failure { message: e.to_string() })
    }
}

async fn read_full(file: &mut tokio::fs::File, buf: &mut [u8]) -> Result<usize, SftpError> {
    let mut n = 0;
    while n < buf.len() {
        match file
            .read(&mut buf[n..])
            .await
            .map_err(|e| SftpError::Failure { message: e.to_string() })?
        {
            0 => break,
            m => n += m,
        }
    }
    Ok(n)
}

fn join(dir: &str, name: &str) -> String {
    if dir.ends_with('/') {
        format!("{dir}{name}")
    } else {
        format!("{dir}/{name}")
    }
}

async fn connect(c: SessionConfig) -> Result<Session, SftpError> {
    let key = PrivateKey::from_openssh(&c.private_key).map_err(conn_err)?;
    let id = EndpointId::from_str(c.endpoint_id.trim()).map_err(|e| conn_err(format!("invalid endpoint id: {e}")))?;

    let mut builder = Endpoint::builder(presets::N0).transport_config(
        QuicTransportConfig::builder()
            .stream_receive_window(VarInt::from_u32(4 * 1024 * 1024))
            .build(),
    );
    let relays: Vec<&str> = c.relays.iter().map(|r| r.trim()).filter(|r| !r.is_empty()).collect();
    if !relays.is_empty() {
        let map = RelayMap::empty();
        for url in relays {
            let url = RelayUrl::from_str(url).map_err(|e| conn_err(format!("invalid relay {url}: {e}")))?;
            let mut config = RelayConfig::from(url.clone());
            if !c.relay_token.is_empty() {
                config = config.with_auth_token(c.relay_token.clone());
            }
            map.insert(url, Arc::new(config));
        }
        builder = builder.relay_mode(RelayMode::Custom(map));
    }
    let endpoint = builder.bind().await.map_err(conn_err)?;

    let result = async {
        let conn = endpoint.connect(id, ALPN).await.map_err(conn_err)?;
        let (send, recv) = conn.open_bi().await.map_err(conn_err)?;

        let config = client::Config {
            preferred: Preferred {
                kex: Cow::Borrowed(&[
                    kex::MLKEM768X25519_SHA256,
                    kex::EXTENSION_SUPPORT_AS_CLIENT,
                    kex::EXTENSION_OPENSSH_STRICT_KEX_AS_CLIENT,
                ]),
                key: Cow::Borrowed(&[KEY]),
                cipher: Cow::Borrowed(&[cipher::CHACHA20_POLY1305, cipher::AES_256_GCM]),
                ..Default::default()
            },
            keepalive_interval: Some(Duration::from_secs(15)),
            keepalive_max: 3,
            ..Default::default()
        };
        // A pin of another algorithm predates post-quantum host keys and could never match.
        let pinned = c.host_key.clone().filter(|k| k.starts_with(&format!("{} ", KEY.as_str())));
        let seen = Arc::new(Mutex::new(None));
        let handler = Client { pinned: pinned.clone(), seen: seen.clone() };
        let mut ssh = match client::connect_stream(Arc::new(config), tokio::io::join(recv, send), handler).await {
            Ok(ssh) => ssh,
            Err(e) => {
                let seen = seen.lock().unwrap().clone();
                return Err(conn_err(match (seen, &pinned) {
                    (Some(seen), Some(pinned)) if seen != *pinned => format!("host key changed to {seen}"),
                    (None, _) => format!("ssh handshake failed, does the server offer mlkem768x25519-sha256 and an ssh-mldsa44-ed25519 host key? ({e})"),
                    _ => format!("ssh: {e}"),
                }));
            }
        };
        let host_key = seen.lock().unwrap().clone().unwrap_or_default();

        let auth = ssh
            .authenticate_publickey(&c.user, PrivateKeyWithHashAlg::new(Arc::new(key), None))
            .await
            .map_err(conn_err)?;
        if !auth.success() {
            return Err(conn_err(format!("the server did not accept the key for {}", c.user)));
        }
        let channel = ssh.channel_open_session().await.map_err(conn_err)?;
        channel.request_subsystem(true, "sftp").await.map_err(conn_err)?;
        let sftp = RawSftpSession::new(channel.into_stream());
        sftp.set_timeout(60);
        let version = sftp.init().await?;
        let posix_rename = version.extensions.contains_key("posix-rename@openssh.com");
        Ok((conn, ssh, sftp, posix_rename, host_key))
    }
    .await;

    match result {
        Ok((conn, ssh, sftp, posix_rename, host_key)) => Ok(Session {
            endpoint,
            conn,
            ssh,
            sftp,
            posix_rename,
            host_key,
        }),
        Err(e) => {
            endpoint.close().await;
            Err(e)
        }
    }
}
