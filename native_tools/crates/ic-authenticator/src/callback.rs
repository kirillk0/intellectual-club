use std::time::Duration;

use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;

use crate::auth::{matches_secret, Error, Result};
use crate::i18n::{Locale, Text};

pub struct Callback {
    pub code: String,
    pub client_id: Option<String>,
}

#[derive(Deserialize)]
struct Query {
    state: String,
    code: Option<String>,
    client_id: Option<String>,
    error: Option<String>,
}

// Ignore unrelated traffic (including browser preconnects) and unbound OAuth errors.
// Only an authenticated response to this particular attempt can consume the listener.
fn parse(request: &[u8], host: &str, state: &str) -> Option<Result<Callback>> {
    let mut headers = [httparse::EMPTY_HEADER; 64];
    let mut req = httparse::Request::new(&mut headers);
    if !req.parse(request).ok()?.is_complete() || req.method != Some("GET") {
        return None;
    }
    let mut hosts = req
        .headers
        .iter()
        .filter(|h| h.name.eq_ignore_ascii_case("host"));
    if hosts.next()?.value != host.as_bytes() || hosts.next().is_some() {
        return None;
    }
    let (path, query) = req.path?.split_once('?')?;
    if path != openai_oauth::CALLBACK_PATH || query.contains('#') {
        return None;
    }
    // Deriving Deserialize also rejects duplicate state/code/client_id parameters.
    let query: Query = serde_urlencoded::from_str(query).ok()?;
    if !matches_secret(&query.state, state) {
        return None;
    }
    if let Some(error) = query.error {
        return Some(Err(if error == "access_denied" {
            Error::Denied
        } else {
            Error::Callback
        }));
    }
    let code = query.code.filter(|v| !v.trim().is_empty());
    Some(
        code.map(|code| Callback {
            code,
            client_id: query.client_id,
        })
        .ok_or(Error::Callback),
    )
}

async fn read(stream: &mut TcpStream, host: &str, state: &str) -> Option<Result<Callback>> {
    let mut buf = [0; 16384];
    let mut len = 0;
    while len < buf.len() {
        let n = stream.read(&mut buf[len..]).await.ok()?;
        if n == 0 {
            return None;
        }
        let start = len.saturating_sub(3);
        len += n;
        if buf[start..len].windows(4).any(|s| s == b"\r\n\r\n") {
            return parse(&buf[..len], host, state);
        }
    }
    None
}

pub async fn receive(
    listener: TcpListener,
    redirect: &str,
    state: &str,
) -> Result<(TcpStream, Result<Callback>)> {
    let host = redirect
        .strip_prefix("http://")
        .and_then(|s| s.strip_suffix(openai_oauth::CALLBACK_PATH))
        .ok_or(Error::Internal)?;
    loop {
        let (mut stream, peer) = listener.accept().await.map_err(|_| Error::Listener)?;
        if !peer.ip().is_loopback() {
            continue;
        }
        let result = timeout(Duration::from_secs(2), read(&mut stream, host, state))
            .await
            .ok()
            .flatten();
        if let Some(result) = result {
            return Ok((stream, result));
        }
        reply(stream, "400 Bad Request", "").await;
    }
}

// Only local constants and translations enter the document. Never include the
// callback URL, credentials or error details supplied by the identity provider.
fn page(locale: Locale, error: Option<Error>) -> String {
    let (status, symbol, title, message) = match error {
        None => (
            "success",
            "m5 12 4.5 4.5L19 7",
            Text::SignedIn,
            Text::ReturnToCopy,
        ),
        Some(Error::Denied) => (
            "cancel",
            "M6 6l12 12M6 18 18 6",
            Text::Cancelled,
            Text::ReturnToRetry,
        ),
        Some(_) => (
            "failure",
            "M12 5v9m0 4v.25",
            Text::Failed,
            Text::ReturnToCheck,
        ),
    };
    include_str!("callback/page.html")
        .replace(
            "{{lang}}",
            match locale {
                Locale::En => "en",
                Locale::Ru => "ru",
            },
        )
        .replace("{{status}}", status)
        .replace("{{symbol}}", symbol)
        .replace("{{title}}", locale.text(title))
        .replace("{{message}}", locale.text(message))
        .replace("{{close}}", locale.text(Text::CloseTab))
        .replace(
            "{{modifier}}",
            if cfg!(target_os = "macos") {
                "⌘"
            } else {
                "Ctrl"
            },
        )
        .replace(
            "{{icon}}",
            include_str!(concat!(env!("OUT_DIR"), "/browser-icon.b64")),
        )
}

pub async fn finish(stream: TcpStream, locale: Locale, error: Option<Error>) {
    reply(stream, "200 OK", &page(locale, error)).await;
}

async fn reply(mut stream: TcpStream, status: &str, body: &str) {
    let response = format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\n\
         Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n\
         Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; img-src data:; \
         frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    // Closing the browser early must not discard a valid grant.
    let _ = timeout(
        Duration::from_secs(1),
        stream.write_all(response.as_bytes()),
    )
    .await;
}

#[cfg(test)]
mod tests;
