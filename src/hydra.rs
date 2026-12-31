use serde::Deserialize;
pub fn pin_name(k: &SourceKey, v: &str) -> String {
    format!("{}-{}", escape(k), escape(v))
}
#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
struct Row {
    pub project: String,
    pub jobset: String,
    pub description: String,
    pub flake: String,
    pub builds: Vec<Build>,
}
#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Build {
    pub id: u64,
    pub job: String,
    pub system: System,
    pub out: StorePath,
    pub nix_name: String,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    pub description: Option<String>,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    pub license: Option<String>,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    pub homepage: Option<String>,
}

fn rev(key: &SourceKey, row: &Row) -> Result<GitRev40> {
    let url = reqwest::Url::parse(&row.flake)?;
    let location = row.flake.split('?').next().unwrap();
    let (repo, mut revision) = if let Some(path) = location.strip_prefix("github:") {
        match path.rsplit_once('/') {
            Some((repo, r)) if repo.contains('/') => (repo, Some(r.to_owned())),
            _ => (path, None),
        }
    } else {
        let path = location
            .strip_prefix("git+https://github.com/")
            .with_context(|| {
                format!(
                    "{}: expected GitHub source {key}, got {location}",
                    row.jobset
                )
            })?;
        (path.strip_suffix(".git").unwrap_or(path), None)
    };
    ensure!(
        repo.eq_ignore_ascii_case(key) && url.fragment().is_none(),
        "{}: expected {key}, got {location}",
        row.jobset
    );
    for (param, value) in url.query_pairs() {
        match param.as_ref() {
            "rev" => ensure!(
                revision.replace(value.into_owned()).is_none(),
                "{}: duplicate rev",
                row.jobset
            ),
            "host" | "owner" | "repo" | "url" => {
                anyhow::bail!("{}: unexpected {param} for {key}", row.jobset)
            }
            _ => (),
        }
    }
    revision
        .with_context(|| format!("{} missing rev in {location}", row.jobset))?
        .try_into()
}

#[derive(Debug)]
pub struct Jobset {
    pub version: Version,
    pub rev: GitRev40,
    pub builds: Vec<Build>,
}
#[derive(Debug, PartialEq, Eq)]
pub enum JobsetState {
    Active,
    Retired,
}
fn pin_description(k: &SourceKey, v: &str) -> String {
    format!("{k} {v} pin")
}
fn classify(k: &SourceKey, s: &Source, row: Row) -> Result<Option<Jobset>> {
    let version = if row.project == "capkgs" {
        s.pins
            .keys()
            .find(|v| row.jobset == pin_name(k, v) && row.description == pin_description(k, v))
            .cloned()
            .map(Version::Pin)
    } else if let Some(tags) = &s.tags
        && row.project == escape(k)
        && let Some(tag) = row.description.strip_suffix(" tag")
    {
        let tag = TagName::try_from(tag.to_owned()).with_context(|| {
            format!("{} malformed description {:?}", row.jobset, row.description)
        })?;
        tags.pattern.is_match(&tag).then_some(Version::Tag(tag))
    } else {
        None
    };
    let Some(version) = version else {
        return Ok(None);
    };
    Ok(Some(Jobset {
        version,
        rev: rev(k, &row)?,
        builds: row.builds,
    }))
}
use crate::model::*;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use sqlx::{PgPool, postgres::PgListener};
use std::collections::BTreeMap;
use tokio::{
    sync::Notify,
    time::{Duration, Instant, sleep_until},
};

const MAX_DEBOUNCE: Duration = Duration::from_secs(30);

pub async fn wait_for_changes(dirty: &Notify, deadline: Option<Instant>) {
    if let Some(t) = deadline {
        tokio::select! {
            _ = sleep_until(t) => return,
            _ = dirty.notified() => (),
        }
    } else {
        dirty.notified().await;
    }
    let limit = Instant::now() + MAX_DEBOUNCE;
    let end = deadline.map_or(limit, |t| t.min(limit));
    loop {
        tokio::select! {
            biased;
            _ = sleep_until(end.min(Instant::now() + crate::DEBOUNCE)) => return,
            _ = dirty.notified() => (),
        }
    }
}

const QUERY: &str = r#"
SELECT w.source, ARRAY(
  SELECT json_build_object('project',j.project,'jobset',j.name,'description',j.description,
    'flake',e.flake,'builds',ARRAY(
      SELECT json_build_object('id',b.id,'job',b.job,'system',b.system,'out',o.path,
        'nix_name',b.nixName,'description',b.description,'license',b.license,'homepage',b.homepage)
      FROM jobsetevalmembers m JOIN builds b ON b.id=m.build
      JOIN buildoutputs o ON o.build=b.id AND o.name='out'
      WHERE m.eval=members.id AND b.job=ANY(w.jobs) AND b.finished=1 AND b.buildstatus=0
      ORDER BY b.id))
  FROM jobsets j
  JOIN LATERAL (
    SELECT flake FROM jobsetevals WHERE jobset_id=j.id ORDER BY id DESC LIMIT 1
  ) e ON true
  -- Hydra records membership only when the set of builds changes.
  LEFT JOIN LATERAL (
    SELECT id FROM jobsetevals WHERE jobset_id=j.id AND hasnewbuilds=1 ORDER BY id DESC LIMIT 1
  ) members ON true
  WHERE j.type=1 AND (
    (w.tags AND j.project=w.project AND j.description LIKE '% tag') OR
    (j.project='capkgs' AND j.name=ANY(w.pins)))
  ORDER BY j.project,j.name
)
FROM jsonb_to_recordset($1) w(source text, project text, tags boolean, pins text[], jobs text[])
"#;
fn decode(value: Value) -> Result<Row> {
    serde_path_to_error::deserialize(&value).map_err(|error| {
        if let Some(serde_path_to_error::Segment::Seq { index }) = error.path().iter().nth(1) {
            let id = &value["builds"][*index]["id"];
            anyhow::anyhow!("build {id}: {error}")
        } else {
            error.into()
        }
    })
}
pub type Rows = BTreeMap<SourceKey, Result<Vec<Jobset>>>;
pub async fn read(pool: &PgPool, c: &Config) -> Result<Rows> {
    let wanted = c
        .sources
        .iter()
        .map(|(k, s)| {
            json!({
                "source": k, "project": escape(k), "tags": s.tags.is_some(),
                "pins": s.pins.keys().map(|v| pin_name(k,v)).collect::<Vec<_>>(),
                "jobs": s.jobs.keys().collect::<Vec<_>>()
            })
        })
        .collect::<Vec<_>>();
    let mut tx = pool.begin().await?;
    sqlx::query("SET TRANSACTION READ ONLY")
        .execute(&mut *tx)
        .await?;
    let rows = sqlx::query_as::<_, (String, Vec<Value>)>(QUERY)
        .bind(Value::Array(wanted))
        .fetch_all(&mut *tx)
        .await?;
    tx.commit().await?;
    rows.into_iter()
        .map(|(key, values)| {
            let key = SourceKey::try_from(key)?;
            let rows = values
                .into_iter()
                .map(|v| {
                    let jobset = format!("jobset {}", v["jobset"]);
                    decode(v)
                        .and_then(|row| classify(&key, &c.sources[&key], row))
                        .context(jobset)
                })
                .filter_map(Result::transpose)
                .collect();
            Ok((key, rows))
        })
        .collect()
}
async fn listen(pool: &PgPool) -> Result<PgListener> {
    let mut l = PgListener::connect_with(pool).await?;
    l.eager_reconnect(false);
    l.listen_all(["build_finished", "eval_added", "jobsets_added"])
        .await?;
    Ok(l)
}
pub async fn notifications(pool: PgPool, dirty: std::sync::Arc<tokio::sync::Notify>) {
    loop {
        match listen(&pool).await {
            Ok(mut l) => {
                dirty.notify_one();
                loop {
                    match l.try_recv().await {
                        Ok(Some(_)) => dirty.notify_one(),
                        result => {
                            eprintln!("Hydra listener disconnected: {result:?}");
                            break;
                        }
                    }
                }
            }
            Err(e) => eprintln!("LISTEN failed: {e}"),
        }
        tokio::time::sleep(crate::DEBOUNCE).await;
    }
}
pub struct ExistingJobset {
    pub name: String,
    pub description: Option<String>,
    pub flake: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct JobsetPut {
    pub name: String,
    pub description: String,
    pub flake: String,
    pub state: JobsetState,
}

impl JobsetPut {
    pub fn body(&self) -> Value {
        let enabled = u8::from(matches!(self.state, JobsetState::Active));
        json!({
            "name": self.name, "description": self.description, "flake": self.flake,
            "enabled": enabled, "visible": enabled, "type": 1, "checkinterval": 3600,
            "keepnr": 3, "schedulingshares": 100, "emailoverride": ""
        })
    }
}

pub fn jobset_puts(
    c: &Config,
    existing: impl IntoIterator<Item = ExistingJobset>,
) -> Result<Vec<JobsetPut>> {
    let mut desired = BTreeMap::new();
    for (key, source) in &c.sources {
        for (version, rev) in &source.pins {
            let name = pin_name(key, version);
            desired.insert(
                name.clone(),
                JobsetPut {
                    name,
                    description: pin_description(key, version),
                    flake: format!("github:{key}/{rev}"),
                    state: JobsetState::Active,
                },
            );
        }
    }
    for ExistingJobset {
        name,
        description,
        flake,
    } in existing
    {
        if let Some(description) = description.filter(|d| d.ends_with(" pin")) {
            let flake = flake.with_context(|| format!("{name} missing flake"))?;
            desired.entry(name.clone()).or_insert(JobsetPut {
                name,
                description,
                flake,
                state: JobsetState::Retired,
            });
        } else {
            ensure!(!desired.contains_key(&name), "unmanaged jobset {name}");
        }
    }
    Ok(desired.into_values().collect())
}

pub async fn jobsets(c: &Config, password_file: &std::path::Path) -> Result<()> {
    let password = std::fs::read_to_string(password_file)
        .with_context(|| format!("read {}", password_file.display()))?;
    let password = password.trim_end();
    ensure!(
        !password.is_empty(),
        "empty Hydra password in {}",
        password_file.display()
    );
    let client = reqwest::Client::builder().cookie_store(true).build()?;
    let url = c.hydra_url.base();
    let request = |method, path: &str| {
        client
            .request(method, format!("{url}/{path}"))
            .header("Accept", "application/json")
            .header("Referer", url)
    };
    request(reqwest::Method::POST, "login")
        .json(&json!({"username":"capkgs","password":password}))
        .send()
        .await?
        .error_for_status()?;
    let pool = PgPool::connect(&c.database).await?;
    let existing = sqlx::query("SELECT name,description,flake FROM jobsets WHERE project='capkgs'")
        .try_map(|row: sqlx::postgres::PgRow| {
            use sqlx::Row as _;
            Ok(ExistingJobset {
                name: row.try_get("name")?,
                description: row.try_get("description")?,
                flake: row.try_get("flake")?,
            })
        })
        .fetch_all(&pool)
        .await?;
    for put in jobset_puts(c, existing)? {
        let res = request(reqwest::Method::PUT, &format!("jobset/capkgs/{}", put.name))
            .json(&put.body())
            .send()
            .await?;
        ensure!(
            res.status().is_success(),
            "PUT {}: {} {}",
            put.name,
            res.status(),
            res.text().await?
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{build, config, parse};
    #[test]
    fn locked_source_identity() -> Result<()> {
        let c = parse(&config())?;
        let (key, source) = c.sources.iter().next().unwrap();
        let rev = "a".repeat(40);
        let row = |desc: &str| {
            let pin = desc.ends_with(" pin");
            Row {
                project: if pin { "capkgs" } else { "o-r-s" }.into(),
                jobset: if pin { "o-r-s-fixed" } else { desc }.into(),
                description: desc.into(),
                flake: format!("git+https://github.com/o/r.s?rev={rev}"),
                builds: vec![build(1)],
            }
        };
        assert!(classify(key, source, row("bad ref tag")).is_err());
        for d in ["main branch", "other tag"] {
            assert!(classify(key, source, row(d))?.is_none());
        }
        for desc in ["v1 tag", "o/r.s fixed pin"] {
            let mut r = row(desc);
            for flake in [
                format!("git+https://github.com/o/r-s?rev={rev}"),
                format!("github:o/r-s/{rev}"),
                format!("github:o/r.s/{rev}?host=example.org"),
                format!("git+https://example.org/o/r.s?rev={rev}"),
                format!("github:o/r.s/{rev}?rev={rev}"),
            ] {
                let mut r = row(desc);
                r.flake = flake;
                assert!(classify(key, source, r).is_err());
            }
            r.flake = format!("git+https://github.com/O/R.S.git?rev={rev}&submodules=1");
            assert!(classify(key, source, r)?.is_some());
        }
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn debounce() {
        let dirty = Notify::new();
        let start = Instant::now();
        dirty.notify_one();
        wait_for_changes(&dirty, None).await;
        assert_eq!(start.elapsed(), crate::DEBOUNCE);
        for retry in [None, Some(Duration::from_secs(2))] {
            let start = Instant::now();
            let busy = async {
                let mut tick = tokio::time::interval(Duration::from_secs(1));
                loop {
                    tick.tick().await;
                    dirty.notify_one();
                }
            };
            tokio::select! {
                _ = wait_for_changes(&dirty, retry.map(|d| start + d)) => (),
                _ = busy => unreachable!(),
                _ = tokio::time::sleep(MAX_DEBOUNCE * 2) => panic!("starved"),
            }
            assert_eq!(start.elapsed(), retry.unwrap_or(MAX_DEBOUNCE));
        }
    }

    #[test]
    fn shape() {
        let mut v = json!({"project":"a","jobset":"a","description":"","flake":"a","builds":[{"id":42,"system":"x-linux","job":"x","out":build(1).out,"nix_name":"a","description":null,"license":null,"homepage":null}]});
        for (field, bad) in [
            ("out", json!("bad")),
            ("id", json!("42")),
            ("system", json!("invalid")),
            ("nix_name", Value::Null),
            ("license", json!(0)),
        ] {
            let old = v["builds"][0][field].take();
            v["builds"][0][field] = bad;
            let message = decode(v.clone()).unwrap_err().to_string();
            assert!(
                message.contains("42") && message.contains(field),
                "{message}"
            );
            v["builds"][0][field] = old;
        }
    }
    #[tokio::test]
    #[ignore = "requires the Hydra schema and fixture"]
    async fn database() -> Result<()> {
        let db = std::env::var("DATABASE_URL")?;
        let pool = PgPool::connect(&db).await?;
        let _listener = listen(&pool).await?;
        let mut cfg = config();
        let rev = "a".repeat(40);
        cfg["sources"] = json!({
            "o/r": {"tags":{"pattern":"^[0-9.]+$","keep":2},"pins":{"pin":rev},
                    "programs":{},"jobs":{"x86_64-linux.a":"a","x86_64-linux.b":"b"}},
            "bad/source":{"tags":null,"pins":{"pin":rev},"programs":{},"jobs":{"job":"pkg"}},
            "no/rows":{"tags":null,"pins":{},"programs":{},"jobs":{"job":"pkg"}}
        });
        let c = parse(&cfg)?;
        let mut result = read(&pool, &c).await?;
        let mut take = |k: &str| {
            result
                .remove(&SourceKey::try_from(k.to_owned()).unwrap())
                .unwrap()
        };
        let error = take("bad/source").unwrap_err();
        assert!(format!("{error:#}").contains("flake"));
        assert!(take("no/rows")?.is_empty());
        let rows = take("o/r")?;
        assert_eq!(
            rows.iter().map(|j| j.version.name()).collect::<Vec<_>>(),
            ["pin", "1.0.0", "2.0.0"]
        );
        assert!(matches!(rows[0].version, Version::Pin(_)));
        assert!(
            rows[1..]
                .iter()
                .all(|j| matches!(j.version, Version::Tag(_)))
        );
        assert_eq!(
            rows.iter()
                .flat_map(|j| &j.builds)
                .map(|b| b.id)
                .collect::<Vec<_>>(),
            [100, 100, 105]
        );
        let build = &rows[0].builds[0];
        assert_eq!(build.nix_name, "a-1.0");
        assert_eq!(build.description.as_deref(), Some("A package"));
        assert_eq!(build.license.as_deref(), Some("MIT, BSD"));
        assert!(build.homepage.is_none());
        let key = SourceKey::try_from("o/r".to_owned())?;
        let plan = c.sources[&key].plan(&rows)?;
        assert_eq!(plan.wanted.len(), 3);
        assert_eq!(plan.wanted.iter().filter(|t| *t.rev == rev).count(), 2);
        Ok(())
    }
}
