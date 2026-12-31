use crate::model::*;
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::{ffi::OsString, os::unix::fs::PermissionsExt, path::Path, time::Duration};
use tokio::process::Command;
const VERSION_TIMEOUT: Duration = Duration::from_secs(30);
const REALISE_TIMEOUT: Duration = Duration::from_secs(7200);
const CA_TIMEOUT: Duration = Duration::from_secs(3600);
const VERIFY_TIMEOUT: Duration = Duration::from_secs(3600);
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Step {
    Realise,
    Program,
    Ca,
    Verify,
    Catalog,
}
impl Step {
    pub fn label(self) -> &'static str {
        match self {
            Self::Realise => "realise",
            Self::Program => "program",
            Self::Ca => "ca",
            Self::Verify => "verify",
            Self::Catalog => "catalog",
        }
    }
}
pub type Conversion = Result<Entry, (Step, anyhow::Error)>;
pub trait Converter {
    async fn convert(&self, c: &Config, t: &Target<'_>) -> Conversion;
}
pub struct NixConverter<'a> {
    s3_credentials_file: &'a Path,
    store_url: String,
    version: String,
}
impl<'a> NixConverter<'a> {
    pub async fn new(c: &Config, s3_credentials_file: &'a Path) -> Result<Self> {
        let nix = run(VERSION_TIMEOUT, Command::new("nix").arg("--version")).await?;
        let version = nix
            .strip_prefix("nix (Nix) ")
            .filter(|s| !s.is_empty())
            .with_context(|| format!("invalid nix version {nix}"))?;
        Ok(Self {
            s3_credentials_file,
            store_url: store_url(c)?,
            version: version.into(),
        })
    }
}

pub(crate) fn store_url(c: &Config) -> Result<String> {
    let mut url = reqwest::Url::parse(&format!("s3://{}", c.bucket))
        .with_context(|| format!("invalid S3 bucket {:?}", c.bucket))?;
    ensure!(
        url.host_str() == Some(&c.bucket)
            && url.path().is_empty()
            && url.query().is_none()
            && url.fragment().is_none(),
        "invalid S3 bucket {:?}",
        c.bucket
    );
    url.query_pairs_mut()
        .append_pair("endpoint", c.s3_endpoint.base())
        .append_pair("region", &c.region)
        .append_pair("compression", "zstd");
    // Nix decodes percent escapes in store URIs, not form-encoded spaces.
    Ok(url.as_str().replace('+', "%20"))
}
// Deserialization restores a checkpoint from the publisher's private bucket.
#[derive(Clone, Debug, PartialEq, serde::Deserialize, serde::Serialize)]
#[serde(transparent)]
pub struct VerifiedPath(StorePath);

impl VerifiedPath {
    async fn verify(store: &str, path: StorePath) -> Result<Self> {
        run(
            VERIFY_TIMEOUT,
            Command::new("nix").args([
                "store",
                "verify",
                "--recursive",
                "--store",
                store,
                "--option",
                "trusted-public-keys",
                "",
                "--option",
                "substituters",
                "",
                &*path,
            ]),
        )
        .await?;
        Ok(Self(path))
    }
}

async fn run(limit: Duration, command: &mut Command) -> Result<String> {
    let output = tokio::time::timeout(limit, command.kill_on_drop(true).output())
        .await
        .with_context(|| format!("timeout {limit:?}: {command:?}"))?
        .with_context(|| format!("run {command:?}"))?;
    ensure!(
        output.status.success(),
        "{command:?} {}: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    Ok(String::from_utf8(output.stdout)?.trim().to_owned())
}
async fn realise(out: &str) -> Result<()> {
    run(
        REALISE_TIMEOUT,
        Command::new("nix-store").args(["--realise", out]),
    )
    .await?;
    ensure!(
        std::path::Path::new(out).is_dir(),
        "{out} is not a directory"
    );
    Ok(())
}

pub(crate) fn pname(name: &str) -> &str {
    for (i, _) in name.match_indices('-') {
        if name
            .as_bytes()
            .get(i + 1)
            .is_some_and(|c| !c.is_ascii_alphabetic())
        {
            return &name[..i];
        }
    }
    name
}
fn list_bin(out: &StorePath) -> Result<Vec<(OsString, bool)>> {
    use std::io::ErrorKind::NotFound;
    let bin = Path::new(&**out).join("bin");
    let entries = match bin.read_dir() {
        Ok(entries) => entries,
        Err(e) if e.kind() == NotFound => return Ok(vec![]),
        Err(e) => return Err(e).with_context(|| format!("list {}", bin.display())),
    };
    entries
        .map(|entry| {
            let entry = entry.with_context(|| format!("list {}", bin.display()))?;
            let executable = match entry.path().metadata() {
                Ok(m) => m.is_file() && m.permissions().mode() & 0o111 != 0,
                Err(e) if e.kind() == NotFound => false,
                Err(e) => {
                    return Err(e).with_context(|| format!("inspect {}", entry.path().display()));
                }
            };
            Ok((entry.file_name(), executable))
        })
        .collect()
}

pub(crate) fn main_program(
    t: &Target<'_>,
    bin: &[(OsString, bool)],
) -> Result<Option<ProgramName>> {
    let binary = &t.program.name;
    let executable = bin
        .iter()
        .any(|(name, executable)| name == &**binary && *executable);
    ensure!(
        executable || !t.program.required,
        "missing or non-executable program {}/bin/{binary}",
        t.build.out
    );
    Ok(executable.then(|| binary.clone()))
}

async fn rewrite(url: &str, out: &str, s3_credentials_file: &Path) -> Result<StorePath> {
    let ca: Value = serde_json::from_str(
        &run(
            CA_TIMEOUT,
            Command::new("nix")
                .env("AWS_SHARED_CREDENTIALS_FILE", s3_credentials_file)
                .args([
                    "store",
                    "make-content-addressed",
                    "--json",
                    "--to",
                    url,
                    out,
                ]),
        )
        .await?,
    )?;
    serde_json::from_value(ca["rewrites"][out].clone())
        .with_context(|| format!("missing rewrite for {out} in {ca}"))
}

impl Converter for NixConverter<'_> {
    async fn convert(&self, c: &Config, t: &Target<'_>) -> Conversion {
        let b = t.build;
        realise(&b.out).await.map_err(|e| (Step::Realise, e))?;
        let main_program = list_bin(&b.out)
            .and_then(|bin| main_program(t, &bin))
            .map_err(|e| (Step::Program, e))?;
        let path = rewrite(&self.store_url, &b.out, self.s3_credentials_file)
            .await
            .map_err(|e| (Step::Ca, e))?;
        let path = VerifiedPath::verify(c.store.base(), path)
            .await
            .map_err(|e| (Step::Verify, e))?;
        Ok(Entry {
            path,
            rev: t.rev.clone(),
            version: t.version.clone(),
            job: b.job.clone(),
            build: b.id,
            pname: pname(&b.nix_name).into(),
            meta: Meta {
                description: b.description.clone(),
                license: b.license.clone(),
                homepage: b.homepage.clone(),
                main_program,
            },
            nix: self.version.clone(),
        })
    }
}
