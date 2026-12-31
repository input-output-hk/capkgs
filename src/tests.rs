use super::*;
use axum::body::Bytes;
use hydra::{Build, ExistingJobset, Jobset, JobsetPut, JobsetState, jobset_puts, pin_name};
use serde_json::{Value, json};
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
};
pub(super) fn config() -> Value {
    json!({"hydraUrl":"http://hydra","database":"postgresql:///hydra","store":"http://cache","bucket":"b","s3Endpoint":"http://store","region":"auto","listen":"127.0.0.1:8800","sources":{"o/r.s":{"tags":{"pattern":"^v[0-9.]+$","keep":2},"pins":{"fixed":"a".repeat(40)},"jobs":{"job":"pkg"},"programs":{}}}})
}
pub(super) fn parse(v: &Value) -> Result<Config> {
    Config::parse(&serde_json::to_vec(v)?)
}

#[test]
fn command_credentials() {
    assert!(Cli::try_parse_from(["capkgs", "check", "--config", "config"]).is_ok());
    assert!(Cli::try_parse_from(["capkgs", "check"]).is_err());
    let s3 = "--s3-credentials-file";
    let hydra = "--hydra-password-file";
    for (command, required, wrong) in [("serve", s3, hydra), ("jobsets", hydra, s3)] {
        let parse = |args: &[&str]| {
            Cli::try_parse_from(["capkgs", command].into_iter().chain(args.iter().copied()))
        };
        assert!(parse(&["--config", "config", required, "file"]).is_ok());
        assert!(parse(&["--config", "config"]).is_err());
        assert!(parse(&[required, "file"]).is_err());
        assert!(parse(&["--config", "config", required, "file", wrong, "other"]).is_err());
        let help = parse(&["--help"]).err().unwrap().to_string();
        assert!(help.contains(required) && help.contains("--config") && !help.contains(wrong));
    }
}

#[tokio::test]
async fn file_errors_name_the_path() -> Result<()> {
    let c = parse(&config())?;
    for name in ["Cargo.toml", "missing/capkgs.json"] {
        let path = Path::new(name);
        assert!(read_config(path).err().unwrap().to_string().contains(name));
        assert!(
            Store::new(&c, path)
                .err()
                .unwrap()
                .to_string()
                .contains(name)
        );
    }
    let path = Path::new("missing/password");
    assert!(
        hydra::jobsets(&c, path)
            .await
            .unwrap_err()
            .to_string()
            .contains("missing/password")
    );
    Ok(())
}

#[test]
fn required_fields_and_names() {
    let c = parse(&config()).unwrap();
    let k = c.sources.keys().next().unwrap();
    assert_eq!(pin_name(k, "v1.2/3"), "o-r-s-v1-2-3");
    for field in config().as_object().unwrap().keys() {
        let mut v = config();
        v.as_object_mut().unwrap().remove(field);
        assert!(parse(&v).is_err(), "{field}");
    }
    for field in ["tags", "pins", "jobs", "programs"] {
        let mut v = config();
        v["sources"]["o/r.s"].as_object_mut().unwrap().remove(field);
        assert!(parse(&v).is_err());
    }
    for bad in [
        json!({"jobs":{}}),
        json!({"programs":{"unknown":"bin"}}),
        json!({"programs":{"pkg":""}}),
        json!({"programs":{"pkg":"."}}),
        json!({"programs":{"pkg":".."}}),
        json!({"programs":{"pkg":"bin/tool"}}),
        json!({"pins":{"x":"bad"}}),
        json!({"pins":{"bad pin":"a".repeat(40)}}),
        json!({"tags":{"keep":1,"pattern":"^[$"}}),
        json!({"tags":{"keep":0,"pattern":"^v$"}}),
        json!({"tags":{"pattern":"v","keep":1}}),
        json!({"other":1}),
    ] {
        let mut v = config();
        v["sources"]["o/r.s"]
            .as_object_mut()
            .unwrap()
            .extend(bad.as_object().unwrap().clone());
        assert!(parse(&v).is_err());
    }
    for field in ["hydraUrl", "store", "s3Endpoint"] {
        let mut v = config();
        v[field] = json!("ftp://example.com");
        assert!(parse(&v).is_err(), "{field}");
    }
    for bad in ["o/..", "o/.", "a/b/c", "/r"] {
        assert!(SourceKey::try_from(bad.to_owned()).is_err());
    }
}
#[test]
fn s3_query_values_are_encoded_once() -> Result<()> {
    let mut v = config();
    let endpoint = "https://store/path?key=a+b&other=1";
    let region = "a b&c+";
    v["s3Endpoint"] = json!(endpoint);
    v["region"] = json!(region);
    let url = reqwest::Url::parse(&convert::store_url(&parse(&v)?)?)?;
    assert_eq!(url.host_str(), Some("b"));
    assert!(url.as_str().contains("a%20b"));
    let pairs = url.query_pairs().collect::<BTreeMap<_, _>>();
    assert_eq!(pairs["endpoint"], endpoint);
    assert_eq!(pairs["region"], region);
    assert_eq!(pairs["compression"], "zstd");
    Ok(())
}

fn existing(name: &str, description: &str) -> ExistingJobset {
    ExistingJobset {
        name: name.into(),
        description: Some(description.into()),
        flake: Some(format!("github:o/r.s/{}", "b".repeat(40))),
    }
}

#[test]
fn create_and_refresh_pin() -> Result<()> {
    let c = parse(&config())?;
    let desired = jobset_puts(&c, [])?;
    assert_eq!(
        desired,
        [JobsetPut {
            name: "o-r-s-fixed".into(),
            description: "o/r.s fixed pin".into(),
            flake: format!("github:o/r.s/{}", "a".repeat(40)),
            state: JobsetState::Active,
        }]
    );
    let active = desired[0].body();
    assert_eq!(active["enabled"], 1);
    assert_eq!(active["visible"], 1);
    let old = existing("o-r-s-fixed", "o/r.s fixed pin");
    assert_eq!(jobset_puts(&c, [old])?, desired);
    Ok(())
}

#[test]
fn retire_removed_pins_in_name_order() -> Result<()> {
    let c = parse(&config())?;
    let removed = existing("o-r-s-early", "o/r.s early pin");
    let unmanaged = existing("other", "other branch");
    let puts = jobset_puts(&c, [unmanaged, removed])?;
    assert_eq!(puts.len(), 2);
    assert_eq!(
        puts[0],
        JobsetPut {
            name: "o-r-s-early".into(),
            description: "o/r.s early pin".into(),
            flake: format!("github:o/r.s/{}", "b".repeat(40)),
            state: JobsetState::Retired,
        }
    );
    let retired = puts[0].body();
    assert_eq!(retired["enabled"], 0);
    assert_eq!(retired["visible"], 0);
    assert_eq!(puts[1].state, JobsetState::Active);
    Ok(())
}

#[test]
fn reject_unsafe_jobset_plan() -> Result<()> {
    let c = parse(&config())?;
    let collision = existing("o-r-s-fixed", "branch");
    assert_eq!(
        jobset_puts(&c, [collision]).unwrap_err().to_string(),
        "unmanaged jobset o-r-s-fixed"
    );
    let mut broken = existing("old", "old pin");
    broken.flake = None;
    assert_eq!(
        jobset_puts(&c, [broken]).unwrap_err().to_string(),
        "old missing flake"
    );
    Ok(())
}

pub(super) fn build(id: u64) -> Build {
    Build {
        id,
        nix_name: "pkg-1".into(),
        description: None,
        license: None,
        homepage: None,
        job: "job".into(),
        system: "x-linux".to_owned().try_into().unwrap(),
        out: StorePath::try_from("/nix/store/0123456789abcdfghijklmnpqrsvwxyz-out".to_owned())
            .unwrap(),
    }
}
fn tag(v: &str, id: u64) -> Jobset {
    Jobset {
        version: Version::Tag(v.to_owned().try_into().unwrap()),
        rev: "a".repeat(40).try_into().unwrap(),
        builds: vec![build(id)],
    }
}
fn pin(id: u64) -> Jobset {
    Jobset {
        version: Version::Pin("fixed".to_owned().try_into().unwrap()),
        rev: "a".repeat(40).try_into().unwrap(),
        builds: vec![build(id)],
    }
}
fn entry(t: &Target<'_>) -> Result<Entry> {
    let mut value = serde_json::to_value(&t.version)?;
    value.as_object_mut().unwrap().extend(
        json!({
            "path":t.build.out,"rev":t.rev,"job":t.build.job,"build":t.build.id,
            "pname":"pkg","meta":{},"nix":"2.35"
        })
        .as_object()
        .unwrap()
        .clone(),
    );
    Ok(serde_json::from_value(value)?)
}
#[test]
fn main_program() -> Result<()> {
    let c = parse(&config())?;
    let rows = [tag("v1", 1)];
    let mut plan = c.sources.values().next().unwrap().plan(&rows)?;
    let target = &mut plan.wanted[0];
    for (name, required) in [("pkg", false), ("tool", true)] {
        target.program = Program {
            name: name.to_owned().try_into()?,
            required,
        };
        let bin = [("other".into(), true), (name.into(), true)];
        assert_eq!(convert::main_program(target, &bin)?.as_deref(), Some(name));
        for bin in [&[][..], &[("other".into(), true), (name.into(), false)]] {
            let result = convert::main_program(target, bin);
            if required {
                assert!(result.unwrap_err().to_string().ends_with("/bin/tool"));
            } else {
                assert_eq!(result?, None);
            }
        }
    }
    Ok(())
}
fn names(cat: &SourceCatalog) -> Vec<String> {
    json!(cat)["x-linux"]["entries"]
        .as_object()
        .unwrap()
        .keys()
        .cloned()
        .collect()
}
fn prunes_all(cat: &SourceCatalog, plan: &Plan<'_>) -> Result<bool> {
    let mut next = cat.clone();
    next.prune(plan)?;
    Ok(next.is_empty())
}
#[test]
fn versions_and_catalog() -> Result<()> {
    let mut c = parse(&config())?;
    let (_, s) = c.sources.iter_mut().next().unwrap();
    let mut rows = vec![tag("v1", 99), tag("v2", 2), tag("v3.0", 2), pin(6)];
    let plan = s.plan(&rows)?;
    assert_eq!(
        plan.wanted
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        ["pkg-v3-0", "pkg-v2", "pkg-fixed"]
    );
    let mut cat = SourceCatalog::default();
    cat.prune(&plan)?;
    for t in &plan.wanted {
        cat.put(t, entry(t)?);
        assert!(!cat.pending(&plan).iter().any(|other| other.name == t.name));
    }
    assert_eq!(
        catalog::decode("example.json", &catalog::encode(&cat)?)?,
        (cat.clone(), false)
    );
    rows[2].rev = "b".repeat(40).try_into()?;
    rows.push(tag("v4", 7));
    let plan = s.plan(&rows)?;
    cat.prune(&plan)?;
    assert!(
        cat.pending(&plan)
            .iter()
            .any(|t| t.name == plan.wanted[1].name)
    );
    assert_eq!(names(&cat), ["pkg-fixed", "pkg-v3-0"]);
    s.jobs.insert("job".into(), "new".to_owned().try_into()?);
    assert!(prunes_all(&cat, &s.plan(&rows)?)?);
    s.jobs.insert("job".into(), "pkg".to_owned().try_into()?);
    s.tags = None;
    cat.prune(&s.plan(&rows)?)?;
    assert_eq!(names(&cat), ["pkg-fixed"]);
    s.pins.clear();
    assert!(prunes_all(&cat, &s.plan(&rows)?)?);
    Ok(())
}

#[test]
fn same_package_two_systems() -> Result<()> {
    let mut c = parse(&config())?;
    let (_, s) = c.sources.iter_mut().next().unwrap();
    let mut rows = [tag("v1", 1)];
    let builds = &mut rows[0].builds;
    builds[0].system = "x86_64-linux".to_owned().try_into()?;
    let mut other = build(2);
    other.job = "other".into();
    other.system = "aarch64-linux".to_owned().try_into()?;
    builds.push(other);
    s.jobs.insert("other".into(), "pkg".to_owned().try_into()?);
    let plan = s.plan(&rows)?;
    let mut cat = SourceCatalog::default();
    cat.prune(&plan)?;
    for t in &plan.wanted {
        cat.put(t, entry(t)?);
    }
    for system in ["x86_64-linux", "aarch64-linux"] {
        assert!(json!(cat)[system]["entries"]["pkg-v1"].is_object());
    }
    let builds = &mut rows[0].builds;
    builds[1].system = "x86_64-linux".to_owned().try_into()?;
    assert!(SourceCatalog::default().prune(&s.plan(&rows)?).is_err());
    let builds = &mut rows[0].builds;
    builds.remove(0);
    assert!(cat.clone().prune(&s.plan(&rows)?).is_err());
    Ok(())
}

#[test]
fn pin_waiting_and_tag_collision() -> Result<()> {
    let mut c = parse(&config())?;
    let (_, s) = c.sources.iter_mut().next().unwrap();
    assert!(matches!(
        &s.plan(&[])?.waiting[..],
        [(_, PinWaiting::Missing)]
    ));
    s.pins
        .insert("fixed".to_owned().try_into()?, "b".repeat(40).try_into()?);
    assert!(matches!(
        &s.plan(&[pin(1)])?.waiting[..],
        [(_, PinWaiting::Stale { .. })]
    ));
    s.pins
        .insert("fixed".to_owned().try_into()?, "a".repeat(40).try_into()?);
    let rows = [pin(1)];
    let plan = s.plan(&rows)?;
    let t = &plan.wanted[0];
    let mut cat = SourceCatalog::default();
    cat.put(t, entry(t)?);
    let rows = [tag("fixed", 2)];
    assert!(s.plan(&rows).is_err());
    s.pins.clear();
    let plan = s.plan(&rows)?;
    assert!(cat.pending(&plan).len() == 1);
    cat.prune(&plan)?;
    assert!(cat.is_empty());
    Ok(())
}
#[test]
fn retry() -> Result<()> {
    let now = Instant::now();
    let c = parse(&config())?;
    let (k, s) = c.sources.iter().next().unwrap();
    let rows = [tag("v1", 1), tag("v2", 1)];
    let plan = s.plan(&rows)?;
    let mut health = retry::Health::default();
    health.source_succeeded(k);
    health.target_failed(k, (&plan.wanted[0]).into(), Step::Ca, now);
    assert!(!health.target_ready(k, &plan.wanted[0], now));
    assert!(health.target_ready(k, &plan.wanted[1], now));
    let deadline = health.deadline().unwrap();
    assert_eq!(deadline, now + BACKOFF);
    assert!(health.target_ready(k, &plan.wanted[0], deadline));
    let now = now + Duration::from_secs(10);
    health.source_failed(k, BACKOFF, now);
    assert!(!health.source_ready(k, now));
    assert!(health.deadline().unwrap() > deadline);
    health.pins_waiting(
        k,
        vec![("fixed".to_owned().try_into()?, PinWaiting::Missing)],
    );
    health.reconcile_finished(true, now);
    let counts = [(k.clone(), Some(2))].into();
    assert_eq!(
        health.render(&counts, now),
        concat!(
            "capkgs_seconds_since_completion 0\ncapkgs_seconds_since_success inf\n",
            "capkgs_failed_publications_total 0\n",
            "capkgs_entries{source=\"o/r.s\"} 2\ncapkgs_source_failed{source=\"o/r.s\"} 1\ncapkgs_failed_targets{source=\"o/r.s\"} 0\n",
            "capkgs_failed_sources_total{source=\"o/r.s\"} 1\ncapkgs_failed_targets_total{source=\"o/r.s\",step=\"ca\"} 1\n",
            "capkgs_pin_waiting{source=\"o/r.s\",version=\"fixed\",reason=\"missing\"} 1\n"
        )
    );
    let now = now + BACKOFF;
    assert!(health.source_ready(k, now));
    assert!(
        health
            .render(&counts, now)
            .contains("capkgs_source_failed{source=\"o/r.s\"} 0\n")
    );
    health.source_succeeded(k);
    health.reconcile_finished(true, now);
    assert!(health.render(&counts, now).contains("success inf"));
    health.pins_waiting(k, vec![]);
    health.target_failed(k, (&plan.wanted[0]).into(), Step::Verify, now);
    health.reconcile_finished(true, now);
    assert!(health.render(&counts, now).contains("success inf"));
    health.retain_pending(k, &[&plan.wanted[1]], now);
    assert_eq!(health.deadline(), None);
    health.reconcile_finished(false, now);
    assert!(health.render(&counts, now).contains("success inf"));
    health.reconcile_finished(true, now);
    let now = now + Duration::from_secs(5);
    health.reconcile_finished(false, now);
    assert!(
        health
            .render(&counts, now)
            .starts_with("capkgs_seconds_since_completion 0\ncapkgs_seconds_since_success 5\n")
    );
    Ok(())
}
#[test]
fn nar_hash_matches_nix() -> Result<()> {
    use publication::Node::{Directory, File};
    let package = |data: &[u8]| Directory([("pkg.json".into(), File(data.to_vec()))].into());
    let catalog = Directory(
        [
            ("a".into(), package(b"{}")),
            ("a-b".into(), package(b"01234567")),
        ]
        .into(),
    );
    let root = Directory(
        [
            ("catalog".into(), catalog),
            ("empty".into(), Directory(Default::default())),
            ("flake.nix".into(), File(b"hello\n".to_vec())),
        ]
        .into(),
    );
    // nix hash path --base32 on the unpacked tree.
    assert_eq!(
        root.archive(1)?.0,
        "0q5kk63qgwfjj0ci1aady9wccpikykw6dqil2mpk33rsk2rc5zjq"
    );
    Ok(())
}

#[test]
fn deterministic_archive() -> Result<()> {
    let mut empty = parse(&config())?;
    empty.sources.clear();
    let all = publication::Publication::new(&empty);
    let first = publication::archive(all.complete().unwrap(), "http://cache", 1)?;
    assert_eq!(
        first,
        publication::archive(all.complete().unwrap(), "http://cache", 1)?
    );
    let second = publication::archive(all.complete().unwrap(), "http://cache", 2)?;
    assert_eq!(first.0, second.0);
    assert_ne!(first.1, second.1);
    Ok(())
}

#[tokio::test]
async fn snapshots() -> Result<()> {
    let now = Instant::now();
    assert_eq!(http::response(None, Default::default()).status(), 503);
    let mut c = parse(&config())?;
    let (k, s) = c.sources.iter().next().unwrap();
    let rows = [tag("v1", 1)];
    let plan = s.plan(&rows)?;
    let t = &plan.wanted[0];
    let mut catalog = SourceCatalog::default();
    catalog.put(t, entry(t)?);
    let mut initial = publication::Publication::new(&c);
    initial.record(k, catalog.clone());
    let (hash, old) = publication::archive(initial.complete().unwrap(), c.store.base(), 1)?;
    initial.record(k, SourceCatalog::default());
    let (empty_hash, _) = publication::archive(initial.complete().unwrap(), c.store.base(), 1)?;
    use axum::{
        Router,
        http::{HeaderMap, StatusCode},
        routing::get,
    };
    let bucket = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    c.s3_endpoint = format!("http://{}", bucket.local_addr()?).try_into()?;
    let store = Store::with_credentials(&c, rusty_s3::Credentials::new("test", "test"))?;
    let app = Router::new()
        .route(
            "/b/capkgs/catalog/o/new.json",
            get(async || StatusCode::NOT_FOUND).put(async || StatusCode::SERVICE_UNAVAILABLE),
        )
        .route(
            "/b/capkgs/catalog/o/r.s.json",
            get(async move || catalog::encode(&catalog).unwrap()).put(
                async |headers: HeaderMap, body: String| {
                    assert_eq!(headers["cache-control"], "no-store");
                    assert_eq!(body, r#"{"format":1,"systems":{}}"#);
                },
            ),
        )
        .route(
            &format!("/b/capkgs/flake/{hash}.tar.gz"),
            get({
                let bytes = old.clone();
                async move || bytes
            }),
        )
        .route(
            &format!("/b/capkgs/flake/{empty_hash}.tar.gz"),
            get(async || StatusCode::NOT_FOUND).put(async move |headers: HeaderMap| {
                assert_eq!(headers["if-none-match"], "*");
                StatusCode::OK
            }),
        );
    tokio::spawn(async move { axum::serve(bucket, app).await.unwrap() });

    let new = SourceKey::try_from("o/new".to_owned())?;
    let empty = store.load(&new).await?;
    assert!(empty.is_empty());
    assert!(
        store
            .save(&new, &empty)
            .await
            .unwrap_err()
            .to_string()
            .contains("503")
    );

    let mut publication = publication::Publication::new(&c);
    assert!(publication.complete().is_none());
    assert_eq!(
        publication.publish(&c, &store, now, 2).await?,
        Publish::Incomplete
    );
    publication.load(&store, k).await?;
    assert!(publication.complete().is_some());
    assert!(publication.due(now));
    assert_eq!(
        publication.publish(&c, &store, now, 2).await?,
        Publish::Current
    );
    assert!(!publication.due(now + Duration::from_secs(600)));
    let response = http::response(publication.served().as_deref(), Default::default());
    let etag = format!("\"{hash}\"");
    assert_eq!(
        response.headers()["link"],
        format!("<http://cache/capkgs/flake/{hash}.tar.gz>; rel=\"immutable\"")
    );
    assert_eq!(response.headers()["etag"], etag);
    assert_eq!(publication.served().unwrap().bytes, old);
    let mut headers = HeaderMap::new();
    headers.insert("if-none-match", etag.parse()?);
    assert_eq!(
        http::response(publication.served().as_deref(), headers).status(),
        304
    );
    publication.prepare(&store, k, &s.plan(&[])?).await?;
    assert!(!publication.due(now + Duration::from_secs(599)));
    let now = now + Duration::from_secs(600);
    assert!(publication.due(now));
    assert_eq!(publication.entries(k), Some(0));
    assert_eq!(
        publication.publish(&c, &store, now, 3).await?,
        Publish::Current
    );
    assert_eq!(
        publication.served().unwrap().etag,
        format!("\"{empty_hash}\"")
    );
    Ok(())
}

#[derive(Default)]
struct MemoryBucket {
    catalogs: RefCell<BTreeMap<SourceKey, Vec<u8>>>,
    snapshots: RefCell<BTreeMap<String, Bytes>>,
    checkpoints: RefCell<Vec<usize>>,
    fail_save: Cell<bool>,
    fail_snapshot: Cell<bool>,
}

impl Bucket for MemoryBucket {
    async fn load(&self, k: &SourceKey) -> Result<SourceCatalog> {
        match self.catalogs.borrow().get(k) {
            Some(data) => Ok(catalog::decode(k, data)?.0),
            None => Ok(SourceCatalog::default()),
        }
    }

    async fn save(&self, k: &SourceKey, catalog: &SourceCatalog) -> Result<()> {
        anyhow::ensure!(!self.fail_save.get(), "cannot save {k}");
        self.catalogs
            .borrow_mut()
            .insert(k.clone(), catalog::encode(catalog)?);
        self.checkpoints.borrow_mut().push(catalog.len());
        Ok(())
    }

    async fn snapshot(&self, key: &str, data: Bytes) -> Result<Bytes> {
        anyhow::ensure!(!self.fail_snapshot.get(), "cannot store {key}");
        Ok(self
            .snapshots
            .borrow_mut()
            .entry(key.into())
            .or_insert(data)
            .clone())
    }
}

#[derive(Default)]
struct FakeConverter {
    attempts: RefCell<Vec<u64>>,
    failures: BTreeMap<u64, Step>,
}

impl Converter for FakeConverter {
    async fn convert(&self, _: &Config, t: &Target<'_>) -> convert::Conversion {
        self.attempts.borrow_mut().push(t.build.id);
        let program = convert::main_program(t, &[]).map_err(|e| (Step::Program, e))?;
        if let Some(step) = self.failures.get(&t.build.id) {
            return Err((*step, anyhow::anyhow!("failed build {}", t.build.id)));
        }
        let mut verified = entry(t).unwrap();
        verified.meta.main_program = program;
        Ok(verified)
    }
}

struct Fixture {
    config: Config,
    publisher: Publisher,
    bucket: MemoryBucket,
    converter: FakeConverter,
    now: Instant,
}

impl Fixture {
    fn new(config: Config) -> Self {
        Self {
            publisher: Publisher::new(&config),
            config,
            bucket: MemoryBucket::default(),
            converter: FakeConverter::default(),
            now: Instant::now(),
        }
    }

    async fn restore(&mut self) {
        self.publisher
            .restore(&self.config, &self.bucket, || self.now)
            .await;
    }

    async fn reconcile(&mut self, jobs: Vec<Jobset>) -> Result<()> {
        let key = SourceKey::try_from("o/r.s".to_owned())?;
        let mut rows: hydra::Rows = self
            .config
            .sources
            .keys()
            .map(|k| (k.clone(), Ok(vec![])))
            .collect();
        rows.insert(key, Ok(jobs));
        self.publisher
            .reconcile(
                &self.config,
                &self.bucket,
                Ok(rows),
                &self.converter,
                || self.now,
            )
            .await
    }

    fn metrics(&self) -> String {
        let view = self.publisher.view.borrow();
        view.health.render(&view.counts, self.now)
    }

    fn served(&self) -> Arc<publication::Snapshot> {
        self.publisher.view.borrow().snapshot.clone().unwrap()
    }
}

#[tokio::test]
async fn missing_program_skips_checkpoint() -> Result<()> {
    let mut cfg = config();
    cfg["sources"]["o/r.s"]["programs"] = json!({"pkg":"missing-bin"});
    let mut f = Fixture::new(parse(&cfg)?);
    f.reconcile(vec![pin(1)]).await?;
    assert!(f.metrics().contains("step=\"program\"} 1"));
    assert!(f.bucket.checkpoints.borrow().is_empty());
    assert!(f.bucket.catalogs.borrow().is_empty());
    Ok(())
}

#[tokio::test]
async fn failed_verification_preserves_snapshot() -> Result<()> {
    let mut f = Fixture::new(parse(&config())?);
    f.restore().await;
    let old = f.served();
    f.converter.failures.insert(1, Step::Verify);
    f.reconcile(vec![pin(1)]).await?;
    assert!(f.metrics().contains("step=\"verify\"} 1"));
    assert!(f.bucket.catalogs.borrow().is_empty());
    assert!(Arc::ptr_eq(&old, &f.served()));
    Ok(())
}

#[tokio::test]
async fn checkpoints_and_backoff() -> Result<()> {
    let mut f = Fixture::new(parse(&config())?);
    let jobs = || vec![tag("v1", 1), tag("v2", 2), pin(3)];
    f.converter.failures.insert(2, Step::Realise);
    f.reconcile(jobs()).await?;
    assert_eq!(*f.bucket.checkpoints.borrow(), [1, 2]);
    assert_eq!(f.publisher.health.deadline(), Some(f.now + BACKOFF));
    assert!(f.metrics().contains("step=\"realise\"} 1"));
    f.converter.failures.clear();
    f.reconcile(jobs()).await?;
    assert_eq!(*f.converter.attempts.borrow(), [2, 1, 3]);
    f.now += BACKOFF;
    f.bucket.fail_save.set(true);
    f.reconcile(jobs()).await?;
    assert_eq!(*f.converter.attempts.borrow(), [2, 1, 3, 2]);
    assert!(f.metrics().contains("step=\"catalog\"} 1"));
    assert!(f.metrics().contains("capkgs_entries{source=\"o/r.s\"} 2"));
    f.now += BACKOFF;
    f.bucket.fail_save.set(false);
    f.reconcile(jobs()).await?;
    assert_eq!(*f.bucket.checkpoints.borrow(), [1, 2, 3]);
    assert_eq!(f.publisher.health.deadline(), None);
    Ok(())
}

#[tokio::test]
async fn new_tag_prunes_oldest_and_keeps_pin() -> Result<()> {
    let mut f = Fixture::new(parse(&config())?);
    f.reconcile(vec![tag("v1", 1), tag("v2", 2), pin(3)])
        .await?;
    f.reconcile(vec![tag("v1", 1), tag("v2", 2), pin(3), tag("v3", 4)])
        .await?;
    assert_eq!(*f.bucket.checkpoints.borrow(), [1, 2, 3, 2, 3]);
    assert_eq!(*f.converter.attempts.borrow(), [2, 1, 3, 4]);
    let catalog = f
        .bucket
        .load(&SourceKey::try_from("o/r.s".to_owned())?)
        .await?;
    assert_eq!(names(&catalog), ["pkg-fixed", "pkg-v2", "pkg-v3"]);
    Ok(())
}

#[tokio::test]
async fn restart_reuses_catalog_and_snapshot() -> Result<()> {
    let mut f = Fixture::new(parse(&config())?);
    f.reconcile(vec![pin(1)]).await?;
    let old = f.served();
    f.publisher = Publisher::new(&f.config);
    f.restore().await;
    assert_eq!(old.bytes, f.served().bytes);
    f.reconcile(vec![pin(1)]).await?;
    assert_eq!(*f.converter.attempts.borrow(), [1]);
    assert_eq!(*f.bucket.checkpoints.borrow(), [1]);
    assert_eq!(f.served().etag, old.etag);
    Ok(())
}

#[tokio::test]
async fn unreadable_catalog_blocks_partial_snapshot() -> Result<()> {
    let mut cfg = config();
    cfg["sources"]["bad/source"] =
        json!({"tags":null,"pins":{},"jobs":{"job":"pkg"},"programs":{}});
    let mut f = Fixture::new(parse(&cfg)?);
    let bad = SourceKey::try_from("bad/source".to_owned())?;
    f.reconcile(vec![pin(1)]).await?;
    let previous = f.served();
    f.publisher = Publisher::new(&f.config);
    f.bucket
        .catalogs
        .borrow_mut()
        .insert(bad.clone(), b"invalid".to_vec());
    f.restore().await;
    f.reconcile(vec![pin(1)]).await?;
    assert_eq!(f.publisher.health.deadline(), Some(f.now + LOAD_RETRY));
    assert!(
        f.metrics()
            .contains("capkgs_source_failed{source=\"bad/source\"} 1")
    );
    assert!(f.metrics().contains("capkgs_entries{source=\"o/r.s\"} 1"));
    assert!(f.metrics().contains("seconds_since_success inf"));
    assert!(f.publisher.view.borrow().snapshot.is_none());
    assert_eq!(f.bucket.snapshots.borrow().len(), 1);
    f.bucket.catalogs.borrow_mut().remove(&bad);
    f.now += LOAD_RETRY;
    f.reconcile(vec![pin(1)]).await?;
    assert_eq!(f.served().bytes, previous.bytes);
    assert_eq!(*f.converter.attempts.borrow(), [1]);
    Ok(())
}

#[tokio::test]
async fn failed_promotion_retries_without_reconversion() -> Result<()> {
    let mut f = Fixture::new(parse(&config())?);
    f.reconcile(vec![pin(1)]).await?;
    let old = f.served();
    f.now += Duration::from_secs(10);
    f.bucket.fail_snapshot.set(true);
    let jobs = || vec![pin(1), tag("v1", 2)];
    assert!(
        f.reconcile(jobs())
            .await
            .unwrap_err()
            .to_string()
            .contains("cannot store")
    );
    assert!(Arc::ptr_eq(&old, &f.served()));
    assert!(f.metrics().contains("failed_publications_total 1"));
    assert!(f.metrics().contains("seconds_since_success 10\n"));
    f.bucket.fail_snapshot.set(false);
    f.now += DEBOUNCE;
    f.reconcile(jobs()).await?;
    assert_ne!(old.bytes, f.served().bytes);
    assert_ne!(old.etag, f.served().etag);
    assert!(f.metrics().contains("seconds_since_success 0\n"));
    assert_eq!(*f.converter.attempts.borrow(), [1, 2]);
    Ok(())
}

#[test]
fn derivation_names() {
    for (name, expected) in [
        ("cardano-node-12.0.1", "cardano-node"),
        (
            "cardano-cli-exe-cardano-cli-12.0.0.0",
            "cardano-cli-exe-cardano-cli",
        ),
        ("hello", "hello"),
        ("foo-bar-1.2-pre", "foo-bar"),
    ] {
        assert_eq!(convert::pname(name), expected);
    }
}

#[test]
fn catalog_format_errors_identify_the_file_and_input() {
    for (input, reason) in [
        (json!({}), "missing"),
        (json!({"format":42}), "42"),
        (json!({"format":"1"}), r#""1""#),
        (json!({"format":1}), "missing field"),
        (
            json!({"format":1,"systems":{},"extra":null}),
            "unknown field",
        ),
    ] {
        let err = catalog::decode("o/r.json", input.to_string().as_bytes()).unwrap_err();
        let message = format!("{err:#}");
        assert!(
            message.contains("o/r.json") && message.contains(reason),
            "{message}"
        );
    }
}

#[test]
fn descending_tags() {
    for series in [
        "12.0.1 12.0.0 11.3.0 11.2.4",
        "cardano-cli-12.0.0.0 cardano-cli-11.9.0.0",
        "13.9.0.1 13.9.0.0 13.8.0.0 13.7.3.0",
        "2650.0 2642.0 2630.1-hotfix 2630.0",
        "v2026-10-07 v2026-09-16",
        "v8.0.0 v6.16.0 v6.15.0 v6.14.0.3",
        "11.0a 11.0 10.7",
        "2603.1 2603.1-pre",
        "2147483647 10 2147483648",
    ] {
        for pair in series.split_whitespace().collect::<Vec<_>>().windows(2) {
            assert!(tag_order(pair[0], pair[1]).is_gt(), "{pair:?}");
            assert!(tag_order(pair[1], pair[0]).is_lt(), "{pair:?}");
        }
    }
}
#[test]
fn equal_versions_use_tag_name() {
    assert!(tag_order("1.2", "1.02").is_gt());
    assert!(tag_order("1.2", "1-2").is_gt());
}
