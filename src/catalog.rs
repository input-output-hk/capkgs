use crate::model::{SourceCatalog, SourceKey};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};

pub const DIRECTORY: &str = "catalog";

pub fn filename(key: &SourceKey) -> String {
    format!("{}.json", key.repo())
}

pub fn catalog_key(key: &SourceKey) -> String {
    format!("capkgs/{DIRECTORY}/{}/{}", key.owner(), filename(key))
}

pub fn snapshot_key(hash: &str) -> String {
    format!("capkgs/flake/{hash}.tar.gz")
}

const CURRENT: u64 = 1;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct V1<T> {
    format: u64,
    systems: T,
}

pub fn encode(systems: &SourceCatalog) -> Result<Vec<u8>> {
    Ok(serde_json::to_vec(&V1 {
        format: CURRENT,
        systems,
    })?)
}

/// Add V2 and its decoder, migrate V1 with From<V1> for V2, then switch
/// the encoder and bump CURRENT. Older files need a new checkpoint.
pub fn decode(file: &str, bytes: &[u8]) -> Result<(SourceCatalog, bool)> {
    let value: serde_json::Value =
        serde_json::from_slice(bytes).with_context(|| format!("invalid {file}"))?;
    let format = value
        .get("format")
        .with_context(|| format!("{file}: missing catalog format"))?;
    let catalog = match format.as_u64() {
        Some(1) => {
            serde_json::from_slice::<V1<SourceCatalog>>(bytes)
                .with_context(|| format!("{file}: invalid format {format} catalog"))?
                .systems
        }
        _ => bail!("{file}: unsupported catalog format {format}"),
    };
    Ok((catalog, format != CURRENT))
}
