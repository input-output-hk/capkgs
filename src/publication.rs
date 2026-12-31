use crate::{catalog, model::*, store::Bucket};
use anyhow::{Context, Result};
use axum::body::Bytes;
use flate2::{Compression, write::GzEncoder};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, sync::Arc};
use tokio::time::{Duration, Instant};
const PROMOTE_INTERVAL: Duration = Duration::from_secs(600);
pub struct Complete<'a>(Vec<(&'a SourceKey, &'a SourceCatalog)>);
#[derive(Debug, PartialEq, Eq)]
pub enum Publish {
    Current,
    Incomplete,
}
pub struct Snapshot {
    pub etag: String,
    pub link: String,
    pub bytes: Bytes,
}
pub struct Publication {
    sources: BTreeMap<SourceKey, Option<SourceCatalog>>,
    dirty: bool,
    served: Option<Arc<Snapshot>>,
    promoted_at: Option<Instant>,
}
impl Publication {
    pub fn new(c: &Config) -> Self {
        Self {
            sources: c.sources.keys().map(|k| (k.clone(), None)).collect(),
            dirty: true,
            served: None,
            promoted_at: None,
        }
    }
    pub fn complete(&self) -> Option<Complete<'_>> {
        self.sources
            .iter()
            .map(|(k, s)| s.as_ref().map(|cat| (k, cat)))
            .collect::<Option<_>>()
            .map(Complete)
    }
    pub fn served(&self) -> Option<Arc<Snapshot>> {
        self.served.clone()
    }
    pub fn due(&self, now: Instant) -> bool {
        self.dirty
            && self
                .promoted_at
                .is_none_or(|t| now.duration_since(t) >= PROMOTE_INTERVAL)
    }
    pub fn counts(&self) -> crate::retry::Counts {
        self.sources
            .keys()
            .map(|k| (k.clone(), self.entries(k)))
            .collect()
    }
    fn catalog(&self, k: &SourceKey) -> Option<&SourceCatalog> {
        self.sources.get(k)?.as_ref()
    }
    fn next_catalog(&self, k: &SourceKey) -> Result<SourceCatalog> {
        self.catalog(k)
            .cloned()
            .with_context(|| format!("unknown catalog {k}"))
    }
    pub fn entries(&self, k: &SourceKey) -> Option<usize> {
        self.catalog(k).map(SourceCatalog::len)
    }
    pub(crate) fn record(&mut self, k: &SourceKey, catalog: SourceCatalog) {
        self.sources.insert(k.clone(), Some(catalog));
        self.dirty = true;
    }
    pub async fn load(&mut self, store: &impl Bucket, k: &SourceKey) -> Result<()> {
        if matches!(self.sources.get(k), Some(None)) {
            self.record(k, store.load(k).await?);
        }
        Ok(())
    }
    async fn save(
        &mut self,
        store: &impl Bucket,
        k: &SourceKey,
        next: SourceCatalog,
    ) -> Result<()> {
        if self.catalog(k) != Some(&next) {
            store.save(k, &next).await?;
            self.record(k, next);
        }
        Ok(())
    }
    pub async fn prepare<'a>(
        &mut self,
        store: &impl Bucket,
        k: &SourceKey,
        plan: &'a Plan<'a>,
    ) -> Result<Vec<&'a Target<'a>>> {
        let mut next = self.next_catalog(k)?;
        next.prune(plan)?;
        let pending = next.pending(plan);
        self.save(store, k, next).await?;
        Ok(pending)
    }

    pub async fn checkpoint(
        &mut self,
        entry: Entry,
        store: &impl Bucket,
        k: &SourceKey,
        t: &Target<'_>,
    ) -> Result<()> {
        let mut next = self.next_catalog(k)?;
        next.put(t, entry);
        self.save(store, k, next).await
    }

    pub async fn publish(
        &mut self,
        c: &Config,
        store: &impl Bucket,
        now: Instant,
        mtime: u64,
    ) -> Result<Publish> {
        if !self.dirty {
            return Ok(Publish::Current);
        }
        let Some(all) = self.complete() else {
            return Ok(Publish::Incomplete);
        };
        let (hash, data) = archive(all, c.store.base(), mtime)?;
        let key = catalog::snapshot_key(&hash);
        let bytes = store.snapshot(&key, data).await?;
        self.served = Some(Arc::new(Snapshot {
            etag: format!("\"{hash}\""),
            link: format!("<{}/{key}>; rel=\"immutable\"", c.store.base()),
            bytes,
        }));
        self.dirty = false;
        self.promoted_at = Some(now);
        Ok(Publish::Current)
    }
}

pub fn archive(catalogs: Complete<'_>, store: &str, time: u64) -> Result<(String, Bytes)> {
    use Node::{Directory, File};
    let mut owners = BTreeMap::new();
    for (key, catalog) in catalogs.0.into_iter().filter(|(_, v)| !v.is_empty()) {
        owners
            .entry(key.owner())
            .or_insert_with(BTreeMap::new)
            .insert(
                catalog::filename(key),
                File(crate::catalog::encode(catalog)?),
            );
    }
    let catalog = owners
        .into_iter()
        .map(|(owner, repos)| (owner.to_owned(), Directory(repos)))
        .collect();
    Directory(BTreeMap::from([
        (catalog::DIRECTORY.into(), Directory(catalog)),
        (
            "flake.nix".into(),
            File(include_bytes!("../nix/consumer.nix").to_vec()),
        ),
        (
            "lib.nix".into(),
            File(include_bytes!("../nix/lib.nix").to_vec()),
        ),
        (
            "config.json".into(),
            File(serde_json::to_vec(&serde_json::json!({"store":store}))?),
        ),
    ]))
    .archive(time)
}

pub(crate) enum Node {
    Directory(BTreeMap<String, Node>),
    File(Vec<u8>),
}

fn nar_string(hash: &mut Sha256, bytes: &[u8]) {
    hash.update((bytes.len() as u64).to_le_bytes());
    hash.update(bytes);
    hash.update(&[0; 7][..bytes.len().wrapping_neg() % 8]);
}

fn nix32(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 32] = b"0123456789abcdfghijklmnpqrsvwxyz";
    // Nix reads little-endian groups of five bits, highest group first.
    (0..bytes.len() * 8)
        .step_by(5)
        .rev()
        .map(|bit| {
            let i = bit / 8;
            let pair = u16::from_le_bytes([bytes[i], bytes.get(i + 1).copied().unwrap_or(0)]);
            DIGITS[((pair >> (bit % 8)) & 31) as usize] as char
        })
        .collect()
}

impl Node {
    pub(crate) fn archive(&self, time: u64) -> Result<(String, Bytes)> {
        let mut hash = Sha256::new();
        nar_string(&mut hash, b"nix-archive-1");
        let mut tar = tar::Builder::new(GzEncoder::new(vec![], Compression::default()));
        self.write("source", time, &mut tar, &mut hash)?;
        Ok((nix32(&hash.finalize()), tar.into_inner()?.finish()?.into()))
    }

    fn write(
        &self,
        path: &str,
        time: u64,
        tar: &mut tar::Builder<impl std::io::Write>,
        hash: &mut Sha256,
    ) -> Result<()> {
        let mut h = tar::Header::new_gnu();
        h.set_mtime(time);
        nar_string(hash, b"(");
        nar_string(hash, b"type");
        match self {
            Self::File(bytes) => {
                h.set_mode(0o644);
                h.set_size(bytes.len() as u64);
                tar.append_data(&mut h, path, bytes.as_slice())?;
                nar_string(hash, b"regular");
                nar_string(hash, b"contents");
                nar_string(hash, bytes);
            }
            Self::Directory(entries) => {
                h.set_entry_type(tar::EntryType::Directory);
                h.set_mode(0o755);
                h.set_size(0);
                tar.append_data(&mut h, path, std::io::empty())?;
                nar_string(hash, b"directory");
                for (name, node) in entries {
                    for field in [b"entry".as_slice(), b"(", b"name", name.as_bytes(), b"node"] {
                        nar_string(hash, field);
                    }
                    node.write(&format!("{path}/{name}"), time, tar, hash)?;
                    nar_string(hash, b")");
                }
            }
        }
        nar_string(hash, b")");
        Ok(())
    }
}
