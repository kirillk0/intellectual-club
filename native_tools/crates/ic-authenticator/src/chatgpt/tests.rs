use std::collections::HashMap;

use aws_lc_rs::{
    rand::SystemRandom,
    rsa,
    signature::{KeyPair, RSA_PKCS1_SHA256},
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use serde_json::{json, Value};

use super::*;

const CLIENT: &str = "oaiapp_example";
const HOST: &str = "urn:uuid:12345678-1234-4321-b234-0123456789ab";
const REDIRECT: &str = "http://127.0.0.1:54732/auth/callback";

fn registration() -> Registration {
    Registration::reconnect(&json!({"client_id": CLIENT, "ext_agent_host_id": HOST}).to_string())
        .unwrap()
}

fn query(reg: &Registration) -> HashMap<String, String> {
    let url = reg
        .authorize_url(REDIRECT, "state", "nonce", "challenge")
        .unwrap();
    let url = Url::parse(&url).unwrap();
    assert_eq!(url.origin().ascii_serialization(), ISSUER);
    assert_eq!(url.path(), "/api/accounts/authorize");
    url.query_pairs().into_owned().collect()
}

#[test]
fn registration_uses_fresh_uuid_and_only_the_issued_id_in_the_exchange() {
    let mut reg = Registration::new();
    assert!(issued("client-without-a-fixed-prefix"));
    let params = query(&reg);
    assert_ne!(Registration::new().ext_agent_host_id, reg.ext_agent_host_id);
    assert_eq!(params["ext_agent_host_id"], reg.ext_agent_host_id);
    assert_eq!(params["client_id"], DYNAMIC);
    assert_eq!(params["agent_name_hint"], "Intellectual Club");
    assert_eq!(params["redirect_uri"], REDIRECT);
    assert_eq!(params["state"], "state");
    assert_eq!(params["nonce"], "nonce");
    assert_eq!(params["response_type"], "code");
    assert_eq!(params["code_challenge_method"], "S256");
    assert_eq!(params["code_challenge"], "challenge");
    assert_eq!(
        params["scope"],
        "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    );
    assert_eq!(params["resource"], "https://api.openai.com/v1");

    let client = Client::new();
    assert!(reg
        .token_request(&client, "code", "verifier", REDIRECT)
        .is_err());
    for id in [
        None,
        Some(""),
        Some(DYNAMIC),
        Some("unexpected id"),
        Some("oaiapp_a&b"),
    ] {
        assert_eq!(
            reg.accept_client_id(id.map(str::to_owned)),
            Err(Error::Callback)
        );
    }
    reg.accept_client_id(Some(CLIENT.into())).unwrap();
    assert!(Registration::reconnect(&serde_json::to_string(&reg).unwrap()).is_ok());
    assert!(!query(&reg).contains_key("agent_name_hint"));
    let req = reg
        .token_request(&client, "a+b", "verifier", REDIRECT)
        .unwrap()
        .build()
        .unwrap();
    assert_eq!(req.url().as_str(), TOKEN);
    assert_eq!(req.method(), reqwest::Method::POST);
    let form: HashMap<String, String> =
        serde_urlencoded::from_bytes(req.body().unwrap().as_bytes().unwrap()).unwrap();
    assert_eq!(form.len(), 6);
    assert_eq!(form["grant_type"], "authorization_code");
    assert_eq!(form["client_id"], CLIENT);
    assert_eq!(form["code"], "a+b");
    assert_eq!(form["code_verifier"], "verifier");
    assert_eq!(form["redirect_uri"], REDIRECT);
    assert_eq!(form["resource"], RESOURCE);
}

#[test]
fn reconnect_never_changes_the_selected_registration() {
    let mut reg = registration();
    reg.accept_client_id(None).unwrap();
    reg.accept_client_id(Some(CLIENT.into())).unwrap();
    assert_eq!(
        reg.accept_client_id(Some("oaiapp_different".into())),
        Err(Error::Callback)
    );
    let params = query(&reg);
    assert_eq!(params["ext_agent_host_id"], HOST);
    assert_eq!(params["client_id"], CLIENT);
    assert!(!params.contains_key("agent_name_hint"));
    assert!(!params.contains_key("id_token_hint"));
    for invalid in [
        json!({"client_id": DYNAMIC,"ext_agent_host_id":HOST}),
        json!({"client_id":CLIENT, "ext_agent_host_id":"user@example.com"}),
        json!({"client_id":CLIENT, "ext_agent_host_id":HOST.replace("4321", "1321")}),
        json!({"client_id":CLIENT, "ext_agent_host_id":HOST, "access_token":"unexpected"}),
        json!({"client_id":CLIENT}),
    ] {
        assert!(Registration::reconnect(&invalid.to_string()).is_err());
    }
}

fn identity() -> Value {
    let now = jsonwebtoken::get_current_timestamp();
    json!({"iss": ISSUER, "sub": "subject", "aud": CLIENT, "nonce": "nonce", "iat":now,
        "exp":now + 300, "email":"user@example.com"})
}

#[test]
fn identity_requires_a_trusted_signature_and_all_bound_claims() {
    let pair = rsa::KeyPair::generate(rsa::KeySize::Rsa2048).unwrap();
    let public = rsa::PublicKeyComponents::from(pair.public_key());
    let mut keys: JwkSet = serde_json::from_value(json!({"keys": [{
        "kty":"RSA", "alg":"RS256", "kid":"test", "use":"sig",
        "n":B64.encode(public.n), "e":B64.encode(public.e)
    }]}))
    .unwrap();
    let signed = |claims: &Value| {
        let header = B64.encode(br#"{"alg":"RS256","kid":"test"}"#);
        let input = format!("{header}.{}", B64.encode(claims.to_string()));
        let mut signature = vec![0; pair.public_modulus_len()];
        pair.sign(
            &RSA_PKCS1_SHA256,
            &SystemRandom::new(),
            input.as_bytes(),
            &mut signature,
        )
        .unwrap();
        format!("{input}.{}", B64.encode(signature))
    };
    let token = signed(&identity());
    assert_eq!(
        verify(&token, &keys, CLIENT, "nonce").unwrap().sub,
        "subject"
    );
    assert!(verify(&token, &keys, CLIENT, "other").is_none());
    assert!(verify(&token, &keys, "oaiapp_other", "nonce").is_none());
    let tampered = format!(
        "{}.{}",
        token.rsplit_once('.').unwrap().0,
        B64.encode([0; 256])
    );
    assert!(verify(&tampered, &keys, CLIENT, "nonce").is_none());
    for (key, value) in [
        ("iss", json!("https://other.example")),
        ("aud", Value::Null),
        ("aud", json!([CLIENT, "second"])),
        ("sub", json!(" ")),
        ("exp", json!(1)),
        ("iat", json!(4102444800u64)),
        ("nonce", Value::Null),
        ("azp", json!("wrong")),
    ] {
        let mut claims = identity();
        claims[key] = value;
        assert!(
            verify(&signed(&claims), &keys, CLIENT, "nonce").is_none(),
            "{key}"
        );
    }
    keys.keys.push(keys.keys[0].clone());
    assert!(verify(&token, &keys, CLIENT, "nonce").is_none());
    keys.keys.remove(0);
    keys.keys[0].common.key_id = Some("other".into());
    assert!(verify(&token, &keys, CLIENT, "nonce").is_none());
}

fn response() -> Value {
    json!({"access_token":"access", "refresh_token":"refresh", "id_token":"identity",
        "expires_in":3600, "scope":"email  chatgpt.tokens.use.direct offline_access"})
}

fn import(response: Value, claims: Value) -> Result<Value> {
    let tokens: Tokens = serde_json::from_value(response).unwrap();
    let line = tokens.import(
        &registration(),
        serde_json::from_value(claims).unwrap(),
        1_700_000_000,
    )?;
    assert!(!line.contains(['\r', '\n']));
    Ok(serde_json::from_str(&line).unwrap())
}

#[test]
fn import_is_one_line_with_absolute_times_and_only_granted_scopes() {
    for time in [json!(1700001800), json!("2023-11-15T01:43:20+03:00")] {
        let mut tokens = response();
        tokens["earliest_refresh_at"] = time;
        assert_eq!(
            import(tokens, identity()).unwrap(),
            json!({
                "version":1, "ext_agent_host_id":HOST, "client_id":CLIENT, "subject":"subject",
                "email":"user@example.com", "access_token":"access", "refresh_token":"refresh", "id_token":"identity",
                "expires_at":1700003600, "earliest_refresh_at":1700001800,
                "scopes":["email","chatgpt.tokens.use.direct","offline_access"]
            })
        );
    }
    let mut claims = identity();
    claims["email"] = Value::Null;
    let out = import(response(), claims).unwrap();
    assert!(out.get("earliest_refresh_at").is_none());
    assert!(out.get("email").is_none());
}

#[test]
fn incomplete_grants_cannot_be_exported() {
    for (field, value, error) in [
        (
            "scope",
            json!("chatgpt.tokens.use.direct.extra"),
            Error::NoPlan,
        ),
        ("refresh_token", Value::Null, Error::MissingRefresh),
        ("refresh_token", json!(""), Error::MissingRefresh),
        ("access_token", json!(""), Error::Exchange),
        ("expires_in", json!(0), Error::Exchange),
        ("expires_in", json!(i64::MAX), Error::Exchange),
    ] {
        let mut tokens = response();
        tokens[field] = value;
        assert_eq!(import(tokens, identity()), Err(error));
    }
}
