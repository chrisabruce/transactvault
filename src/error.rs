//! Application-wide error type. Every controller returns `Result<_, AppError>`,
//! which converts cleanly into an HTTP response with an appropriate status code
//! and user-safe message.

use axum::http::StatusCode;
use axum::response::{Html, IntoResponse, Response};
use thiserror::Error;

/// All request-handling errors funnel through this type.
#[allow(dead_code)]
#[derive(Debug, Error)]
pub enum AppError {
    #[error("not found")]
    NotFound,
    #[error("forbidden")]
    Forbidden,
    #[error("unauthorized")]
    Unauthorized,
    #[error("{0}")]
    Validation(String),
    #[error("conflict: {0}")]
    Conflict(String),
    #[error(transparent)]
    Database(#[from] surrealdb::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Render(#[from] askama::Error),
    #[error(transparent)]
    Internal(#[from] anyhow::Error),
}

impl AppError {
    /// Validation helper so call sites stay terse: `AppError::invalid("x")`.
    pub fn invalid(msg: impl Into<String>) -> Self {
        Self::Validation(msg.into())
    }
}

/// Server-side error detail attached to every [`AppError`] response as
/// a response extension — the full `.source()` chain for internal
/// errors, the message for validation/conflict. Read by the
/// error-capture middleware ([`crate::audit::capture_errors`]) so the
/// `/admin/errors` screen shows the real cause while the response body
/// stays user-safe. Never rendered to end users.
#[derive(Debug, Clone)]
pub struct ErrorDetail(pub String);

impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        let (status, message, detail) = match &self {
            AppError::NotFound => (
                StatusCode::NOT_FOUND,
                "Page not found".to_string(),
                "not found".to_string(),
            ),
            AppError::Forbidden => (
                StatusCode::FORBIDDEN,
                "You don't have access to that.".to_string(),
                "forbidden".to_string(),
            ),
            AppError::Unauthorized => (
                StatusCode::UNAUTHORIZED,
                "Please sign in to continue.".to_string(),
                "unauthorized".to_string(),
            ),
            AppError::Validation(msg) => (StatusCode::BAD_REQUEST, msg.clone(), msg.clone()),
            AppError::Conflict(msg) => (StatusCode::CONFLICT, msg.clone(), msg.clone()),
            other => {
                // Walk the full `.source()` chain into one string so the
                // log shows what actually failed at the bottom (e.g. the
                // Stripe API error body, not just our anyhow context).
                // JSON tracing collapses multi-line Debug, which would
                // otherwise hide the chain past the first message.
                let chain = error_chain(other);
                tracing::error!(error_chain = %chain, "internal server error");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "Something went wrong. Please try again.".to_string(),
                    chain,
                )
            }
        };

        // A 404 can be a mistyped marketing URL, so it goes home. Every
        // other error happens inside the app (a rejected form, a page the
        // role can't see), and the start page is the wrong place to land:
        // send them to the dashboard. Signed-out visitors get bounced from
        // /app to the login page, which is right for them too.
        let (back_href, back_label) = if status == StatusCode::NOT_FOUND {
            ("/", "Back to home")
        } else {
            ("/app", "Back to dashboard")
        };

        let body = Html(format!(
            "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>{code}</title><link rel=\"stylesheet\" href=\"/static/css/main.css?v={ver}\"></head><body><main class=\"error-page\"><h1>{code}</h1><p>{msg}</p><p><a href=\"{back_href}\">{back_label}</a></p></main></body></html>",
            code = status.as_u16(),
            back_href = back_href,
            back_label = back_label,
            msg = html_escape(&message),
            ver = crate::APP_VERSION,
        ));

        // The detail rides along as a response extension for the
        // error-capture middleware; the body above stays user-safe.
        let mut response = (status, body).into_response();
        response.extensions_mut().insert(ErrorDetail(detail));
        response
    }
}

/// Minimal HTML escape for the fallback error page so error messages can't
/// inject markup. Anything user-facing elsewhere should flow through Askama's
/// auto-escaping.
fn html_escape(input: &str) -> String {
    input
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

/// Render an error and every cause from `.source()` as a single line:
/// `outer -> middle -> root`. JSON tracing serializes `?` Debug fields
/// onto one line and silently drops anything past the first message —
/// this helper guarantees the bottom-of-stack reason (the part that
/// usually says *why* something failed) makes it into the log.
pub(crate) fn error_chain(err: &(dyn std::error::Error + 'static)) -> String {
    let mut parts: Vec<String> = vec![err.to_string()];
    let mut cur = err.source();
    while let Some(src) = cur {
        parts.push(src.to_string());
        cur = src.source();
    }
    parts.join(" -> ")
}
