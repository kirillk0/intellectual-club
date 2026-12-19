//! Sign in with ChatGPT (open-source direct token sharing). IC, not this helper,
//! owns the resulting host/registration and checks the subject on reconnect.
use chrono::{DateTime, Utc};
use jsonwebtoken::jwk::{AlgorithmParameters, JwkSet, KeyAlgorithm, KeyOperations, PublicKeyUse};
use jsonwebtoken::{decode, decode_header, Algorithm, DecodingKey, Validation};
use reqwest::{Client, RequestBuilder};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use url::Url;
use uuid::{Uuid, Variant, Version};

use crate::auth::{matches_secret, refresh_token, Error, Result, Secret};

pub const RESOURCE: &str = "https://api.openai.com/v1";
const ISSUER: &str = "https://auth.openai.com";
const AUTHORIZE: &str = "https://auth.openai.com/api/accounts/authorize";
const TOKEN: &str = "https://auth.openai.com/api/accounts/oauth/token";
const JWKS: &str = "https://auth.openai.com/.well-known/jwks.json";
const DYNAMIC: &str = "dynamic_agent_client";
const SCOPES: &str =
    "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
const DIRECT: &str = "chatgpt.tokens.use.direct";

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Registration {
    ext_agent_host_id: String,
    client_id: String,
}

// The registration ID is opaque. The documented "oaiapp_" prefix is only an example.
fn issued(id: &str) -> bool {
    !id.is_empty()
        && id != DYNAMIC
        && id.len() <= 200
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

impl Registration {
    pub fn new() -> Self {
        Self {
            ext_agent_host_id: Uuid::new_v4().urn().to_string(),
            client_id: DYNAMIC.to_owned(),
        }
    }

    pub fn reconnect(json: &str) -> Result<Self> {
        let json = json.trim();
        if json.len() > 1024 || json.contains(['\r', '\n']) {
            return Err(Error::Reconnect);
        }
        let reg: Self = serde_json::from_str(json).map_err(|_| Error::Reconnect)?;
        let uuid = Uuid::parse_str(&reg.ext_agent_host_id).map_err(|_| Error::Reconnect)?;
        if uuid.get_version() != Some(Version::Random)
            || uuid.get_variant() != Variant::RFC4122
            || uuid.urn().to_string() != reg.ext_agent_host_id
            || !issued(&reg.client_id)
        {
            return Err(Error::Reconnect);
        }
        Ok(reg)
    }

    pub fn authorize_url(
        &self,
        redirect: &str,
        state: &str,
        nonce: &str,
        challenge: &str,
    ) -> Result<String> {
        let mut url = Url::parse(AUTHORIZE).map_err(|_| Error::Internal)?;
        url.query_pairs_mut().extend_pairs([
            ("client_id", self.client_id.as_str()),
            ("ext_agent_host_id", &self.ext_agent_host_id),
            ("response_type", "code"),
            ("redirect_uri", redirect),
            ("scope", SCOPES),
            ("resource", RESOURCE),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", challenge),
        ]);
        if self.client_id == DYNAMIC {
            url.query_pairs_mut()
                .append_pair("agent_name_hint", "Intellectual Club");
        }
        Ok(url.into())
    }

    pub fn accept_client_id(&mut self, id: Option<String>) -> Result<()> {
        if self.client_id == DYNAMIC {
            self.client_id = id.filter(|id| issued(id)).ok_or(Error::Callback)?;
        } else if id.is_some_and(|id| id != self.client_id) {
            return Err(Error::Callback);
        }
        Ok(())
    }

    fn token_request(
        &self,
        client: &Client,
        code: &str,
        verifier: &str,
        redirect: &str,
    ) -> Result<RequestBuilder> {
        if !issued(&self.client_id) {
            return Err(Error::Callback);
        }
        Ok(client.post(TOKEN).form(&[
            ("grant_type", "authorization_code"),
            ("client_id", self.client_id.as_str()),
            ("code", code),
            ("code_verifier", verifier),
            ("redirect_uri", redirect),
            ("resource", RESOURCE),
        ]))
    }

    pub async fn exchange(
        &self,
        client: &Client,
        code: &str,
        verifier: &str,
        redirect: &str,
        nonce: &str,
    ) -> Result<Secret> {
        let request = self.token_request(client, code, verifier, redirect)?;
        let tokens: Tokens = fetch(request, Error::Exchange).await?;
        let received = Utc::now().timestamp();
        // Fetch only from the fixed issuer, never a URL/key supplied by the token.
        let keys = fetch(client.get(JWKS), Error::Identity).await?;
        let claims =
            verify(&tokens.id_token, &keys, &self.client_id, nonce).ok_or(Error::Identity)?;
        tokens.import(self, claims, received)
    }
}

async fn fetch<T: DeserializeOwned>(request: RequestBuilder, invalid: Error) -> Result<T> {
    let mut response = request.send().await.map_err(|_| Error::Network)?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(invalid);
    }
    let mut bytes = zeroize::Zeroizing::new(Vec::new());
    while let Some(chunk) = response.chunk().await.map_err(|_| Error::Network)? {
        if bytes.len() + chunk.len() > 1024 * 1024 {
            return Err(invalid);
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_| invalid)
}

#[derive(Deserialize)]
struct Claims {
    iss: String,
    aud: serde_json::Value,
    sub: String,
    nonce: String,
    iat: u64,
    exp: u64,
    azp: Option<String>,
    email: Option<String>,
}

fn verify(token: &str, keys: &JwkSet, client_id: &str, nonce: &str) -> Option<Claims> {
    let header = decode_header(token).ok()?;
    let kid = header.kid.filter(|s| !s.trim().is_empty())?;
    let mut matching = keys
        .keys
        .iter()
        .filter(|k| k.common.key_id.as_ref() == Some(&kid));
    let key = matching.next()?;
    if header.alg != Algorithm::RS256
        || matching.next().is_some()
        || !matches!(key.algorithm, AlgorithmParameters::RSA(_))
        || !matches!(key.common.key_algorithm, None | Some(KeyAlgorithm::RS256))
        || !matches!(
            key.common.public_key_use,
            None | Some(PublicKeyUse::Signature)
        )
        || key
            .common
            .key_operations
            .as_ref()
            .is_some_and(|ops| !ops.contains(&KeyOperations::Verify))
    {
        return None;
    }
    let mut validation = Validation::new(Algorithm::RS256);
    validation.set_required_spec_claims(&["iss", "aud", "exp", "sub"]);
    validation.set_issuer(&[ISSUER]);
    validation.set_audience(&[client_id]);
    validation.validate_nbf = true;
    validation.leeway = 0;
    let key = DecodingKey::from_jwk(key).ok()?;
    let claims = decode::<Claims>(token, &key, &validation).ok()?.claims;
    let now = jsonwebtoken::get_current_timestamp();
    (claims.iss == ISSUER
        && claims.iat <= now + 5
        && claims.exp > now
        && claims.exp > claims.iat
        && claims.azp.as_deref().is_none_or(|azp| azp == client_id)
        && (claims.aud.as_array().is_none_or(|aud| aud.len() <= 1) || claims.azp.is_some())
        && !claims.sub.is_empty()
        && !claims.sub.contains(char::is_whitespace)
        && matches_secret(&claims.nonce, nonce))
    .then_some(claims)
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RefreshAt {
    Seconds(i64),
    Rfc3339(DateTime<Utc>),
}

#[derive(Deserialize)]
struct Tokens {
    access_token: String,
    refresh_token: Option<String>,
    id_token: String,
    expires_in: i64,
    earliest_refresh_at: Option<RefreshAt>,
    #[serde(default)]
    scope: String,
}

#[derive(Serialize)]
struct Import<'a> {
    version: u8,
    #[serde(flatten)]
    registration: &'a Registration,
    subject: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    email: Option<String>,
    access_token: &'a str,
    refresh_token: &'a str,
    id_token: &'a str,
    expires_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    earliest_refresh_at: Option<i64>,
    scopes: Vec<&'a str>,
}

impl Tokens {
    fn import(&self, registration: &Registration, claims: Claims, received: i64) -> Result<Secret> {
        let scopes: Vec<_> = self.scope.split_ascii_whitespace().collect();
        if !scopes.contains(&DIRECT) {
            return Err(Error::NoPlan);
        }
        let refresh_token = refresh_token(self.refresh_token.as_deref())?;
        let expires_at = received
            .checked_add(self.expires_in)
            .ok_or(Error::Exchange)?;
        let earliest_refresh_at = self.earliest_refresh_at.as_ref().map(|t| match t {
            RefreshAt::Seconds(t) => *t,
            RefreshAt::Rfc3339(t) => t.timestamp(),
        });
        if self.access_token.is_empty()
            || self.access_token.contains(char::is_whitespace)
            || self.expires_in <= 0
            || earliest_refresh_at.is_some_and(|t| t <= 0)
        {
            return Err(Error::Exchange);
        }
        serde_json::to_string(&Import {
            version: 1,
            registration,
            subject: &claims.sub,
            email: claims.email.filter(|s| !s.trim().is_empty()),
            access_token: &self.access_token,
            refresh_token,
            id_token: &self.id_token,
            expires_at,
            earliest_refresh_at,
            scopes,
        })
        .map(Secret::new)
        .map_err(|_| Error::Internal)
    }
}

#[cfg(test)]
mod tests;
