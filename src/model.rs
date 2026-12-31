use crate::hydra::{Build, Jobset, pin_name};
use anyhow::{Context, Result, ensure};
use regex::Regex;
use reqwest::Url;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap as Map, BTreeSet};
macro_rules! validated {
    ($ty:ident,$pattern:literal $(, $check:expr)?) => {
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
        #[serde(try_from = "String")]
        pub struct $ty(String);
        impl TryFrom<String> for $ty {
            type Error = anyhow::Error;
            fn try_from(value: String) -> Result<Self> {
                static VALID: std::sync::LazyLock<Regex> =
                    std::sync::LazyLock::new(|| Regex::new($pattern).unwrap());
                ensure!(
                    VALID.is_match(&value) $(&& $check(&value))?,
                    "invalid {}: {:?}",
                    stringify!($ty),
                    value
                );
                Ok(Self(value))
            }
        }
        impl std::ops::Deref for $ty {
            type Target = str;
            fn deref(&self) -> &str {
                &self.0
            }
        }
        impl std::fmt::Display for $ty {
            fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                self.0.fmt(f)
            }
        }
    };
}
fn no_dot_segments(value: &str) -> bool {
    !value.split('/').any(|s| matches!(s, "." | ".."))
}
validated!(
    SourceKey,
    r"^[A-Za-z_][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$",
    no_dot_segments
);
validated!(System, r"^[a-z0-9_]+-[a-z0-9_-]+$");
validated!(PinName, r"^[a-zA-Z0-9_./-]+$");
validated!(TagName, r"^\S+$");
validated!(GitRev40, r"^[a-f0-9]{40}$");
validated!(ProgramName, r"^[^/\x00]+$", no_dot_segments);
validated!(PackageName, r"^[a-zA-Z0-9_-]+$");
validated!(
    StorePath,
    r"^/nix/store/[0123456789abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]+$"
);

impl SourceKey {
    fn parts(&self) -> (&str, &str) {
        self.split_once('/').expect("validated owner/repo")
    }
    pub fn owner(&self) -> &str {
        self.parts().0
    }
    pub fn repo(&self) -> &str {
        self.parts().1
    }
}

#[derive(Deserialize)]
#[serde(try_from = "String")]
pub struct HttpUrl(Url);

impl TryFrom<String> for HttpUrl {
    type Error = anyhow::Error;
    fn try_from(value: String) -> Result<Self> {
        let url = Url::parse(&value).with_context(|| format!("invalid URL {value:?}"))?;
        ensure!(
            matches!(url.scheme(), "http" | "https")
                && url.host().is_some()
                && !value.chars().any(char::is_whitespace),
            "invalid URL {value:?}"
        );
        Ok(Self(url))
    }
}
impl HttpUrl {
    pub fn base(&self) -> &str {
        if self.0.query().is_some() || self.0.fragment().is_some() {
            self.0.as_str()
        } else {
            self.0.as_str().trim_end_matches('/')
        }
    }
    pub fn url(&self) -> &Url {
        &self.0
    }
}

#[derive(Deserialize)]
#[serde(try_from = "String")]
pub struct TagPattern(Regex);
impl TryFrom<String> for TagPattern {
    type Error = anyhow::Error;
    fn try_from(pattern: String) -> Result<Self> {
        ensure!(
            pattern.starts_with('^') && pattern.ends_with('$'),
            "unanchored pattern {pattern}"
        );
        Ok(Self(Regex::new(&pattern)?))
    }
}
impl TagPattern {
    pub fn is_match(&self, tag: &TagName) -> bool {
        self.0.is_match(tag)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Config {
    pub hydra_url: HttpUrl,
    pub database: String,
    pub store: HttpUrl,
    pub bucket: String,
    pub region: String,
    pub s3_endpoint: HttpUrl,
    pub listen: std::net::SocketAddr,
    pub sources: Map<SourceKey, Source>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Source {
    #[serde(deserialize_with = "Deserialize::deserialize")]
    pub tags: Option<Tags>,
    pub pins: Map<PinName, GitRev40>,
    pub jobs: Map<String, PackageName>,
    pub programs: Map<PackageName, ProgramName>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tags {
    pub pattern: TagPattern,
    pub keep: std::num::NonZeroUsize,
}
impl Config {
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let c: Self = serde_json::from_slice(bytes)?;
        ensure!(
            !c.bucket.is_empty() && !c.region.is_empty() && !c.database.is_empty(),
            "empty bucket, region or database"
        );
        let mut names = BTreeSet::new();
        for (key, s) in &c.sources {
            ensure!(
                !s.jobs.is_empty() && s.jobs.keys().all(|j| !j.is_empty()),
                "{key}: invalid jobs {:?}",
                s.jobs
            );
            for package in s.programs.keys() {
                ensure!(
                    s.jobs.values().any(|p| p == package),
                    "{key}: programs names package {package} absent from jobs"
                );
            }
            ensure!(names.insert(escape(key)), "duplicate project {key}");
            for v in s.pins.keys() {
                ensure!(names.insert(pin_name(key, v)), "duplicate pin {key} {v}");
            }
        }
        Ok(c)
    }
}
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(tag = "kind", content = "version", rename_all = "lowercase")]
pub enum Version {
    Tag(TagName),
    Pin(PinName),
}
impl Version {
    pub fn name(&self) -> &str {
        match self {
            Self::Tag(s) => s,
            Self::Pin(s) => s,
        }
    }
}
/// The executable a target's entry names as mainProgram.
pub struct Program {
    pub name: ProgramName,
    pub required: bool,
}
impl Program {
    fn accepts(&self, recorded: Option<&ProgramName>) -> bool {
        recorded.map_or(!self.required, |name| name == &self.name)
    }
}
pub struct Target<'a> {
    pub build: &'a Build,
    pub program: Program,
    pub name: String,
    pub version: Version,
    pub rev: GitRev40,
}
#[derive(Clone, Debug)]
pub enum PinWaiting {
    Missing,
    Stale { hydra: GitRev40 },
}
impl std::fmt::Display for PinWaiting {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Missing => f.write_str(self.reason()),
            Self::Stale { hydra } => write!(f, "{} Hydra {hydra}", self.reason()),
        }
    }
}
impl PinWaiting {
    pub fn reason(&self) -> &'static str {
        match self {
            Self::Missing => "missing",
            Self::Stale { .. } => "stale",
        }
    }
}
pub struct Plan<'a> {
    pub waiting: Vec<(PinName, PinWaiting)>,
    pub wanted: Vec<Target<'a>>,
    jobs: &'a Map<String, PackageName>,
    versions: Vec<Version>,
}
pub fn escape(raw: &str) -> String {
    raw.replace(
        |c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-',
        "-",
    )
}
fn name(p: &PackageName, v: &str) -> String {
    format!("{p}-{}", escape(v))
}
pub(crate) fn tag_order(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering::*;
    fn next<'a>(rest: &mut &'a str) -> &'a str {
        let s = rest.trim_start_matches(['.', '-']);
        let numeric = s.starts_with(|c: char| c.is_ascii_digit());
        let end = s
            .find(|c: char| matches!(c, '.' | '-') || c.is_ascii_digit() != numeric)
            .unwrap_or(s.len());
        *rest = &s[end..];
        &s[..end]
    }
    let (mut left, mut right) = (a, b);
    loop {
        let (x, y) = (next(&mut left), next(&mut right));
        let order = match (x, y) {
            ("", "") => return a.cmp(b),
            ("pre", "pre") => Equal,
            ("pre", _) => Less,
            (_, "pre") => Greater,
            // Nix parses components as signed 32-bit integers, treating overflow as text.
            _ => match (x.parse::<i32>(), y.parse::<i32>()) {
                (Ok(i), Ok(j)) => i.cmp(&j),
                (Ok(_), _) => Greater,
                (_, Ok(_)) => Less,
                _ => x.cmp(y),
            },
        };
        if order != Equal {
            return order;
        }
    }
}

impl Source {
    pub fn plan<'a>(&'a self, rows: &'a [Jobset]) -> Result<Plan<'a>> {
        let mut versions = vec![];
        let mut targets = vec![];
        let mut add = |v: Version, row: Option<&'a Jobset>| -> Result<()> {
            ensure!(
                !versions.iter().any(|old: &Version| old.name() == v.name()),
                "duplicate version {v:?}"
            );
            if let Some(row) = row {
                for b in &row.builds {
                    if let Some(p) = self.jobs.get(&b.job) {
                        let configured = self.programs.get(p);
                        targets.push(Target {
                            build: b,
                            program: Program {
                                name: configured
                                    .cloned()
                                    .unwrap_or_else(|| ProgramName(p.0.clone())),
                                required: configured.is_some(),
                            },
                            name: name(p, v.name()),
                            version: v.clone(),
                            rev: row.rev.clone(),
                        });
                    }
                }
            }
            versions.push(v);
            Ok(())
        };
        if let Some(t) = &self.tags {
            let mut tags: Vec<_> = rows
                .iter()
                .filter(|row| matches!(row.version, Version::Tag(_)))
                .collect();
            tags.sort_by(|a, b| tag_order(b.version.name(), a.version.name()));
            for row in tags.into_iter().take(t.keep.get()) {
                add(row.version.clone(), Some(row))?;
            }
        }
        let mut waiting = vec![];
        for (v, r) in &self.pins {
            let version = Version::Pin(v.clone());
            let current = match rows.iter().find(|row| row.version == version) {
                Some(row) if &row.rev != r => {
                    waiting.push((
                        v.clone(),
                        PinWaiting::Stale {
                            hydra: row.rev.clone(),
                        },
                    ));
                    None
                }
                None => {
                    waiting.push((v.clone(), PinWaiting::Missing));
                    None
                }
                row => row,
            };
            add(version, current)?;
        }
        Ok(Plan {
            waiting,
            versions,
            wanted: targets,
            jobs: &self.jobs,
        })
    }
}
#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Meta {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub homepage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub main_program: Option<ProgramName>,
}
#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Entry {
    pub path: crate::convert::VerifiedPath,
    pub rev: GitRev40,
    #[serde(flatten)]
    pub version: Version,
    pub job: String,
    pub build: u64,
    pub pname: String,
    pub meta: Meta,
    pub nix: String,
}
#[derive(Default, Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(deny_unknown_fields)]
struct Packages {
    entries: Map<String, Entry>,
}
#[derive(Default, Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(transparent)]
pub struct SourceCatalog(Map<System, Packages>);
impl SourceCatalog {
    pub fn len(&self) -> usize {
        self.0.values().map(|p| p.entries.len()).sum()
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    pub fn prune(&mut self, plan: &Plan<'_>) -> Result<()> {
        self.0.retain(|_, packages| {
            packages.entries.retain(|n, e| {
                plan.versions.contains(&e.version)
                    && plan
                        .jobs
                        .get(&e.job)
                        .is_some_and(|p| name(p, e.version.name()) == *n)
            });
            !packages.entries.is_empty()
        });

        // A retained entry can still occupy a name while its job has no successful build.
        let mut names = BTreeSet::new();
        for t in &plan.wanted {
            let system = &t.build.system;
            ensure!(
                names.insert((system, &t.name)),
                "name collision {system} {}",
                t.name
            );
            if let Some(old) = self.0.get(system).and_then(|p| p.entries.get(&t.name)) {
                ensure!(
                    old.job == t.build.job && old.version == t.version,
                    "name collision {system} {}",
                    t.name
                );
            }
        }
        Ok(())
    }
    pub fn put(&mut self, t: &Target<'_>, entry: Entry) {
        let packages = self.0.entry(t.build.system.clone()).or_default();
        packages.entries.insert(t.name.clone(), entry);
    }
    pub fn pending<'p>(&self, plan: &'p Plan<'p>) -> Vec<&'p Target<'p>> {
        plan.wanted
            .iter()
            .filter(|t| {
                !self
                    .0
                    .get(&t.build.system)
                    .and_then(|p| p.entries.get(&t.name))
                    .is_some_and(|e| {
                        e.rev == t.rev
                            && e.job == t.build.job
                            && e.version == t.version
                            && t.program.accepts(e.meta.main_program.as_ref())
                    })
            })
            .collect()
    }
}
