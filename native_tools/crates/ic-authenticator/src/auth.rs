use std::time::Duration;

use openai_oauth as codex;
use reqwest::Client;
use subtle::ConstantTimeEq;
use tokio::net::TcpListener;
use zeroize::Zeroizing;

use crate::{callback, chatgpt::Registration, i18n::Locale};

pub const TIMEOUT: Duration = Duration::from_secs(300);

#[derive(Clone)]
pub enum Flow {
    ChatGpt(Registration),
    Codex,
}

pub enum Progress {
    Waiting(String),
    Exchanging,
}

// Only these codes cross the worker/UI boundary, never provider-supplied error details.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Reconnect,
    Listener,
    Denied,
    Callback,
    Network,
    Exchange,
    MissingRefresh,
    NoPlan,
    Identity,
    Timeout,
    Internal,
}

pub type Result<T> = std::result::Result<T, Error>;
pub type Secret = Zeroizing<String>;

pub fn matches_secret(actual: &str, expected: &str) -> bool {
    !expected.is_empty() && bool::from(actual.as_bytes().ct_eq(expected.as_bytes()))
}

pub fn refresh_token(value: Option<&str>) -> Result<&str> {
    value
        .filter(|v| !v.is_empty() && !v.contains(char::is_whitespace))
        .ok_or(Error::MissingRefresh)
}

fn codex_import(tokens: &serde_json::Value) -> Result<Secret> {
    let token = refresh_token(tokens["refresh_token"].as_str())?;
    Ok(Secret::new(token.to_owned()))
}

impl Flow {
    pub async fn authorize(&mut self, notify: impl Fn(Progress), locale: Locale) -> Result<Secret> {
        let port = match self {
            Self::ChatGpt(_) => 0,
            Self::Codex => codex::PORT,
        };
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port))
            .await
            .map_err(|_| Error::Listener)?;
        let address = listener.local_addr().map_err(|_| Error::Listener)?;
        let pkce = codex::generate_pkce().map_err(|_| Error::Internal)?;
        let state = codex::generate_state().map_err(|_| Error::Internal)?;
        let nonce = codex::generate_state().map_err(|_| Error::Internal)?;
        let redirect = match self {
            Self::ChatGpt(_) => format!("http://{address}{}", codex::CALLBACK_PATH),
            Self::Codex => codex::REDIRECT_URI.to_owned(),
        };
        let url = match self {
            Self::ChatGpt(reg) => {
                reg.authorize_url(&redirect, &state, &nonce, &pkce.code_challenge)?
            }
            Self::Codex => {
                codex::build_auth_url(&pkce.code_challenge, &state).map_err(|_| Error::Internal)?
            }
        };
        notify(Progress::Waiting(url));
        let (browser, callback) = callback::receive(listener, &redirect, &state).await?;
        let result = match callback {
            Ok(callback) => {
                notify(Progress::Exchanging);
                self.exchange(callback, &pkce.code_verifier, &redirect, &nonce)
                    .await
            }
            Err(error) => Err(error),
        };
        // A received code is not yet a successful sign-in.
        callback::finish(browser, locale, result.as_ref().err().copied()).await;
        result
    }

    async fn exchange(
        &mut self,
        callback: callback::Callback,
        verifier: &str,
        redirect: &str,
        nonce: &str,
    ) -> Result<Secret> {
        if let Self::ChatGpt(reg) = self {
            // Keep the issued ID on a failed exchange so Retry uses the same registration.
            reg.accept_client_id(callback.client_id)?;
        }
        let client = Client::builder()
            .https_only(true)
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(30))
            .build()
            .map_err(|_| Error::Internal)?;
        match self {
            Self::ChatGpt(reg) => {
                reg.exchange(&client, &callback.code, verifier, redirect, nonce)
                    .await
            }
            Self::Codex => {
                let form = codex::authorization_code_form(&callback.code, verifier);
                let tokens = codex::post_token_form(&client, &form, "OAuth")
                    .await
                    .map_err(|_| Error::Exchange)?;
                codex_import(&tokens)
            }
        }
    }
}

#[cfg(test)]
mod tests;
