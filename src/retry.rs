use crate::{
    BACKOFF,
    model::{GitRev40, PinName, SourceKey, Target},
};
use std::collections::BTreeMap;
use tokio::time::{Duration, Instant};

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct TargetKey {
    name: String,
    rev: GitRev40,
    build: u64,
}

impl std::fmt::Display for TargetKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} {}", self.name, self.rev)
    }
}

impl From<&Target<'_>> for TargetKey {
    fn from(t: &Target<'_>) -> Self {
        Self {
            name: t.name.clone(),
            rev: t.rev.clone(),
            build: t.build.id,
        }
    }
}

use crate::{convert::Step, model::PinWaiting};
pub type Counts = BTreeMap<SourceKey, Option<usize>>;
#[derive(Clone)]
pub enum SourceRetry {
    Backoff(Instant),
    Healthy(BTreeMap<TargetKey, Instant>),
}
#[derive(Clone, Default)]
pub struct Health {
    retry: BTreeMap<SourceKey, SourceRetry>,
    failed_targets_total: BTreeMap<(SourceKey, Step), u64>,
    failed_sources_total: BTreeMap<SourceKey, u64>,
    failed_publications_total: u64,
    waiting: BTreeMap<SourceKey, Vec<(PinName, PinWaiting)>>,
    completion: Option<Instant>,
    success: Option<Instant>,
}
impl Health {
    pub fn publication_failed(&mut self) {
        self.failed_publications_total += 1;
    }
    pub fn source_succeeded(&mut self, k: &SourceKey) {
        if !matches!(self.retry.get(k), Some(SourceRetry::Healthy(_))) {
            self.retry
                .insert(k.clone(), SourceRetry::Healthy(BTreeMap::new()));
        }
    }
    pub fn retain_pending(&mut self, k: &SourceKey, pending: &[&Target<'_>], now: Instant) {
        if let Some(SourceRetry::Healthy(retries)) = self.retry.get_mut(k) {
            let keys = pending
                .iter()
                .copied()
                .map(TargetKey::from)
                .collect::<std::collections::BTreeSet<_>>();
            retries.retain(|key, until| *until > now && keys.contains(key));
        }
    }
    pub fn source_failed(&mut self, k: &SourceKey, delay: Duration, now: Instant) {
        self.retry
            .insert(k.clone(), SourceRetry::Backoff(now + delay));
        *self.failed_sources_total.entry(k.clone()).or_default() += 1;
    }
    pub fn target_failed(&mut self, k: &SourceKey, key: TargetKey, step: Step, now: Instant) {
        *self
            .failed_targets_total
            .entry((k.clone(), step))
            .or_default() += 1;
        let Some(SourceRetry::Healthy(targets)) = self.retry.get_mut(k) else {
            unreachable!("target before successful plan for {k}")
        };
        targets.insert(key, now + BACKOFF);
    }
    pub fn pins_waiting(&mut self, k: &SourceKey, pins: Vec<(PinName, PinWaiting)>) {
        self.waiting.insert(k.clone(), pins);
    }
    pub fn source_ready(&self, k: &SourceKey, now: Instant) -> bool {
        !matches!(self.retry.get(k), Some(SourceRetry::Backoff(t)) if *t > now)
    }
    pub fn target_ready(&self, k: &SourceKey, t: &Target<'_>, now: Instant) -> bool {
        match self.retry.get(k) {
            Some(SourceRetry::Healthy(m)) => m.get(&t.into()).is_none_or(|v| *v <= now),
            _ => unreachable!("target before successful plan for {k}"),
        }
    }
    pub fn deadline(&self) -> Option<Instant> {
        self.retry
            .values()
            .filter_map(|s| match s {
                SourceRetry::Backoff(t) => Some(*t),
                SourceRetry::Healthy(m) => m.values().min().copied(),
            })
            .min()
    }
    pub fn reconcile_finished(&mut self, published: bool, now: Instant) {
        self.completion = Some(now);
        if published && self.deadline().is_none() && self.waiting.values().all(Vec::is_empty) {
            self.success = self.completion;
        }
    }
    pub fn render(&self, counts: &Counts, now: Instant) -> String {
        use std::fmt::Write;
        let age =
            |t: Option<Instant>| t.map_or(f64::INFINITY, |t| now.duration_since(t).as_secs_f64());
        let mut text = format!(
            "capkgs_seconds_since_completion {}\ncapkgs_seconds_since_success {}\n",
            age(self.completion),
            age(self.success)
        );
        writeln!(
            text,
            "capkgs_failed_publications_total {}",
            self.failed_publications_total
        )
        .unwrap();
        for (k, count) in counts {
            if let Some(n) = count {
                writeln!(text, "capkgs_entries{{source=\"{k}\"}} {n}").unwrap();
            }
            let failed = usize::from(count.is_none() || !self.source_ready(k, now));
            let targets = match self.retry.get(k) {
                Some(SourceRetry::Healthy(m)) => m.values().filter(|t| **t > now).count(),
                _ => 0,
            };
            writeln!(text,"capkgs_source_failed{{source=\"{k}\"}} {failed}\ncapkgs_failed_targets{{source=\"{k}\"}} {targets}").unwrap();
        }
        for (k, n) in &self.failed_sources_total {
            writeln!(text, "capkgs_failed_sources_total{{source=\"{k}\"}} {n}").unwrap();
        }
        for ((k, step), n) in &self.failed_targets_total {
            writeln!(
                text,
                "capkgs_failed_targets_total{{source=\"{k}\",step=\"{}\"}} {n}",
                step.label()
            )
            .unwrap();
        }
        for (k, pins) in &self.waiting {
            for (v, w) in pins {
                writeln!(
                    text,
                    "capkgs_pin_waiting{{source=\"{k}\",version=\"{v}\",reason=\"{}\"}} 1",
                    w.reason()
                )
                .unwrap();
            }
        }
        text
    }
}
