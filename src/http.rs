use crate::{
    publication::Snapshot,
    retry::{Counts, Health},
};
use axum::{
    Router,
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
};
use std::sync::Arc;
pub struct View {
    pub snapshot: Option<Arc<Snapshot>>,
    pub health: Health,
    pub counts: Counts,
}
type StateView = tokio::sync::watch::Receiver<View>;
async fn flake(State(state): State<StateView>, h: HeaderMap) -> Response {
    response(state.borrow().snapshot.as_deref(), h)
}
pub fn response(snapshot: Option<&Snapshot>, h: HeaderMap) -> Response {
    let Some(snapshot) = snapshot else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let headers = [
        ("etag", snapshot.etag.as_str()),
        ("link", snapshot.link.as_str()),
        ("cache-control", "no-store"),
    ];
    if h.get("if-none-match")
        .is_some_and(|v| v == snapshot.etag.as_str())
    {
        (StatusCode::NOT_MODIFIED, headers).into_response()
    } else {
        (headers, snapshot.bytes.clone()).into_response()
    }
}
async fn metrics(State(state): State<StateView>) -> String {
    let s = state.borrow();
    s.health.render(&s.counts, tokio::time::Instant::now())
}
pub fn router(state: StateView) -> Router {
    Router::new()
        .route("/flake.tar.gz", get(flake))
        .route("/metrics", get(metrics))
        .with_state(state)
}
