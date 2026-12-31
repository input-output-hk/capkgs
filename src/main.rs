mod catalog;
mod convert;
use convert::{Converter, NixConverter, Step};
mod http;
mod hydra;
mod model;
mod publication;
mod retry;
mod store;
use anyhow::{Context, Result};
use clap::Parser;
use model::*;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, UNIX_EPOCH},
};
use store::*;
use tokio::time::Instant;
const DEBOUNCE: Duration = Duration::from_secs(5);
const BACKOFF: Duration = Duration::from_secs(1800);
const LOAD_RETRY: Duration = Duration::from_secs(60);
use publication::Publish;
struct Publisher {
    publication: publication::Publication,
    view: tokio::sync::watch::Sender<http::View>,
    health: retry::Health,
}
impl Publisher {
    fn new(c: &Config) -> Self {
        let publication = publication::Publication::new(c);
        let health = retry::Health::default();
        let (view, _) = tokio::sync::watch::channel(http::View {
            snapshot: None,
            health: health.clone(),
            counts: publication.counts(),
        });
        Self {
            publication,
            health,
            view,
        }
    }
    fn refresh(&self) {
        self.view.send_replace(http::View {
            snapshot: self.publication.served(),
            health: self.health.clone(),
            counts: self.publication.counts(),
        });
    }
    async fn publish(&mut self, c: &Config, store: &impl Bucket, now: Instant) -> Result<Publish> {
        self.publication
            .publish(c, store, now, UNIX_EPOCH.elapsed()?.as_secs())
            .await
            .inspect_err(|_| self.health.publication_failed())
    }
    async fn promote(&mut self, c: &Config, store: &impl Bucket, now: Instant) {
        if let Err(e) = self.publish(c, store, now).await {
            eprintln!("promotion: {e:#}");
        }
        self.refresh();
    }

    async fn restore(&mut self, c: &Config, store: &impl Bucket, now: impl Fn() -> Instant) {
        for k in c.sources.keys() {
            if let Err(e) = self.publication.load(store, k).await {
                self.source_error(k, e, now());
            }
        }
        self.promote(c, store, now()).await;
    }

    async fn watch(
        &mut self,
        c: &Config,
        store: &impl Bucket,
        pool: &sqlx::PgPool,
        dirty: &tokio::sync::Notify,
        converter: &impl Converter,
    ) -> Result<()> {
        loop {
            let rows = hydra::read(pool, c).await;
            if let Err(e) = self
                .reconcile(c, store, rows, converter, Instant::now)
                .await
            {
                eprintln!("reconcile: {e:#}");
                tokio::time::sleep(DEBOUNCE).await;
                continue;
            }
            hydra::wait_for_changes(dirty, self.health.deadline()).await;
        }
    }
    async fn source(
        &mut self,
        c: &Config,
        k: &SourceKey,
        store: &impl Bucket,
        rows: Result<Vec<hydra::Jobset>>,
        converter: &impl Converter,
        now: impl Fn() -> Instant,
    ) -> Result<()> {
        self.publication.load(store, k).await?;
        let rows = rows?;
        let plan = c.sources[k].plan(&rows)?;
        for (v, w) in &plan.waiting {
            eprintln!("{k} {v} configured {} {w}", c.sources[k].pins[v]);
        }
        self.health.pins_waiting(k, plan.waiting.clone());
        let pending = self.publication.prepare(store, k, &plan).await?;
        self.health.source_succeeded(k);
        let planned_at = now();
        self.health.retain_pending(k, &pending, planned_at);
        let ready = pending
            .into_iter()
            .filter(|t| self.health.target_ready(k, t, planned_at))
            .collect::<Vec<_>>();
        for t in ready {
            let key = retry::TargetKey::from(t);
            let build = format!("{}/build/{}", c.hydra_url.base(), t.build.id);
            let result = async {
                let entry = converter.convert(c, t).await?;
                self.publication
                    .checkpoint(entry, store, k, t)
                    .await
                    .map_err(|e| (Step::Catalog, e))
            }
            .await;
            match result {
                Ok(()) => {
                    eprintln!("published {k} {key} {build}");
                    let checkpointed_at = now();
                    if self.publication.due(checkpointed_at) {
                        self.promote(c, store, checkpointed_at).await;
                    }
                }
                Err((step, e)) => {
                    eprintln!("{k} {key} {build}: {}: {e:#}", step.label());
                    self.health.target_failed(k, key, step, now());
                }
            }
        }
        Ok(())
    }
    fn source_error(&mut self, k: &SourceKey, e: anyhow::Error, now: Instant) {
        eprintln!("{k}: {e:#}");
        let delay = if self.publication.entries(k).is_some() {
            BACKOFF
        } else {
            LOAD_RETRY
        };
        self.health.source_failed(k, delay, now);
    }
    async fn reconcile(
        &mut self,
        c: &Config,
        store: &impl Bucket,
        rows: Result<hydra::Rows>,
        converter: &impl Converter,
        now: impl Fn() -> Instant + Copy,
    ) -> Result<()> {
        let result = async {
            for (k, rows) in rows? {
                if !self.health.source_ready(&k, now()) {
                    continue;
                }
                if let Err(e) = self.source(c, &k, store, rows, converter, now).await {
                    self.source_error(&k, e, now());
                }
                self.refresh();
            }
            self.publish(c, store, now()).await
        }
        .await;
        self.health
            .reconcile_finished(matches!(result, Ok(Publish::Current)), now());
        self.refresh();
        result.map(|_| ())
    }
}
async fn serve(c: Config, s3_credentials_file: &Path) -> Result<()> {
    let mut p = Publisher::new(&c);
    let store = Store::new(&c, s3_credentials_file)?;
    let converter = NixConverter::new(&c, s3_credentials_file).await?;
    let pool = sqlx::PgPool::connect(&c.database).await?;
    let dirty = Arc::new(tokio::sync::Notify::new());
    tokio::spawn(hydra::notifications(pool.clone(), dirty.clone()));
    p.restore(&c, &store, Instant::now).await;
    let listener = tokio::net::TcpListener::bind(c.listen).await?;
    let router = http::router(p.view.subscribe());
    tokio::select! {
        result = axum::serve(listener, router) => Ok(result?),
        result = p.watch(&c, &store, &pool, &dirty, &converter) => result,
    }
}
/// Publish content-addressed packages from Hydra.
#[derive(Parser)]
enum Cli {
    /// Validate the configuration without connecting to any services.
    Check {
        /// Read the capkgs JSON configuration from this file.
        #[arg(long, value_name = "PATH")]
        config: PathBuf,
    },
    /// Convert successful builds and serve the current snapshot.
    Serve {
        /// Read the capkgs JSON configuration from this file.
        #[arg(long, value_name = "PATH")]
        config: PathBuf,
        /// Read S3 credentials from the default AWS profile in this file.
        #[arg(long, value_name = "PATH")]
        s3_credentials_file: PathBuf,
    },
    /// Create, update or retire Hydra jobsets for configured pins.
    Jobsets {
        /// Read the capkgs JSON configuration from this file.
        #[arg(long, value_name = "PATH")]
        config: PathBuf,
        /// Read the password for the capkgs Hydra user from this file.
        #[arg(long, value_name = "PATH")]
        hydra_password_file: PathBuf,
    },
}

fn read_config(path: &Path) -> Result<Config> {
    let bytes = std::fs::read(path).with_context(|| format!("read {}", path.display()))?;
    Config::parse(&bytes).with_context(|| format!("parse {}", path.display()))
}

#[tokio::main]
async fn main() -> Result<()> {
    match Cli::parse() {
        Cli::Check { config } => read_config(&config).map(|_| ()),
        Cli::Serve {
            config,
            s3_credentials_file,
        } => serve(read_config(&config)?, &s3_credentials_file).await,
        Cli::Jobsets {
            config,
            hydra_password_file,
        } => hydra::jobsets(&read_config(&config)?, &hydra_password_file).await,
    }
}
#[cfg(test)]
mod tests;
