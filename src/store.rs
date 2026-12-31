use crate::{catalog::catalog_key, model::*};
use anyhow::{Context, Result, ensure};
use axum::body::Bytes;
use reqwest::{Client, StatusCode};
use rusty_s3::{Credentials, S3Action, UrlStyle};

use std::time::Duration;
const BUCKET_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const BUCKET_REQUEST_TIMEOUT: Duration = Duration::from_secs(300);
const TTL: Duration = Duration::from_secs(300);

pub trait Bucket {
    async fn load(&self, k: &SourceKey) -> Result<SourceCatalog>;
    async fn save(&self, k: &SourceKey, catalog: &SourceCatalog) -> Result<()>;
    async fn snapshot(&self, key: &str, data: Bytes) -> Result<Bytes>;
}

pub struct Store {
    bucket: rusty_s3::Bucket,
    credentials: Credentials,
    http: Client,
}
impl Store {
    pub fn new(c: &Config, path: &std::path::Path) -> Result<Self> {
        let file =
            std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
        let credentials =
            Self::credentials(&file).with_context(|| format!("parse {}", path.display()))?;
        Self::with_credentials(c, credentials)
    }

    fn credentials(file: &str) -> Result<Credentials> {
        let profile = file
            .split("[default]")
            .nth(1)
            .context("missing [default]")?
            .split('[')
            .next()
            .unwrap();
        let field = |key: &str| {
            profile
                .lines()
                .filter_map(|s| s.split_once('='))
                .find(|(k, _)| k.trim() == key)
                .map(|(_, v)| v.trim())
                .filter(|v| !v.is_empty())
                .with_context(|| format!("missing {key}"))
        };
        Ok(Credentials::new(
            field("aws_access_key_id")?,
            field("aws_secret_access_key")?,
        ))
    }

    pub fn with_credentials(c: &Config, credentials: Credentials) -> Result<Self> {
        Ok(Self {
            bucket: rusty_s3::Bucket::new(
                c.s3_endpoint.url().clone(),
                UrlStyle::Path,
                c.bucket.clone(),
                c.region.clone(),
            )?,
            credentials,
            http: Client::builder()
                .connect_timeout(BUCKET_CONNECT_TIMEOUT)
                .timeout(BUCKET_REQUEST_TIMEOUT)
                .build()?,
        })
    }
    async fn get(&self, key: &str) -> Result<Option<Bytes>> {
        let url = self
            .bucket
            .get_object(Some(&self.credentials), key)
            .sign(TTL);
        async {
            let r = self
                .http
                .get(url)
                .send()
                .await
                .map_err(reqwest::Error::without_url)?;
            if r.status() == StatusCode::NOT_FOUND {
                return Ok(None);
            }
            ensure!(r.status().is_success(), "{}", r.status());
            Ok(Some(r.bytes().await.map_err(reqwest::Error::without_url)?))
        }
        .await
        .with_context(|| format!("GET {key}"))
    }
    async fn put(&self, key: &str, (name, value): (&str, &str), body: Bytes) -> Result<StatusCode> {
        let url = self
            .bucket
            .put_object(Some(&self.credentials), key)
            .sign(TTL);
        Ok(self
            .http
            .put(url)
            .header(name, value)
            .body(body)
            .send()
            .await
            .map_err(reqwest::Error::without_url)
            .with_context(|| format!("PUT {key}"))?
            .status())
    }
}

impl Bucket for Store {
    async fn load(&self, k: &SourceKey) -> Result<SourceCatalog> {
        let key = catalog_key(k);
        match self.get(&key).await? {
            Some(bytes) => {
                let (catalog, migrated) = crate::catalog::decode(&key, &bytes)?;
                if migrated {
                    self.save(k, &catalog).await?;
                }
                Ok(catalog)
            }
            None => Ok(SourceCatalog::default()),
        }
    }
    async fn save(&self, k: &SourceKey, catalog: &SourceCatalog) -> Result<()> {
        let key = catalog_key(k);
        let body = crate::catalog::encode(catalog)?;
        let status = self
            .put(&key, ("Cache-Control", "no-store"), body.into())
            .await?;
        ensure!(status.is_success(), "PUT {key}: {status}");
        Ok(())
    }
    async fn snapshot(&self, key: &str, data: Bytes) -> Result<Bytes> {
        if let Some(old) = self.get(key).await? {
            return Ok(old);
        }
        let status = self.put(key, ("If-None-Match", "*"), data.clone()).await?;
        if status == StatusCode::PRECONDITION_FAILED {
            return self
                .get(key)
                .await?
                .with_context(|| format!("missing {key} after conditional PUT"));
        }
        ensure!(status.is_success(), "PUT {key}: {status}");
        Ok(data)
    }
}
