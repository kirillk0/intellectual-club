use super::*;
use crate::auth::{Flow, Progress};
use crate::chatgpt::Registration;

const HOST: &str = "127.0.0.1:17777";

fn request(query: &str) -> String {
    format!("GET /auth/callback?{query} HTTP/1.1\r\nHost: {HOST}\r\n\r\n")
}

#[test]
fn callback_is_bound_to_get_host_path_and_single_state_even_for_errors() {
    let ok = request("state=expected&code=a%2Bb&scope=ignored&client_id=oaiapp_test");
    let data = parse(ok.as_bytes(), HOST, "expected").unwrap().unwrap();
    assert_eq!(data.code, "a+b");
    assert_eq!(data.client_id.as_deref(), Some("oaiapp_test"));
    for invalid in [
        ok.replace("GET", "POST"),
        ok.replace("/auth/callback", "//auth/callback"),
        ok.replace(HOST, "example.org"),
        ok.replace(HOST, &format!("{HOST}\r\nHost: {HOST}")),
        request("code=missing-state"),
        request("state=expected&state=bad&code=x"),
        request("state=expected&code=x&code=y"),
        request("state=bad&error=access_denied"),
        request("state=expected&code=x&client_id=a&client_id=b"),
    ] {
        assert!(parse(invalid.as_bytes(), HOST, "expected").is_none());
    }
    let denied =
        request("state=expected&code=ignored&error=access_denied&error_description=private");
    assert!(matches!(
        parse(denied.as_bytes(), HOST, "expected"),
        Some(Err(Error::Denied))
    ));
}

#[test]
fn browser_pages_are_localized_and_distinguish_success_denial_and_failure() {
    for locale in [Locale::Ru, Locale::En] {
        for (error, title, message) in [
            (None, Text::SignedIn, Text::ReturnToCopy),
            (Some(Error::Denied), Text::Cancelled, Text::ReturnToRetry),
            (Some(Error::Identity), Text::Failed, Text::ReturnToCheck),
        ] {
            let html = page(locale, error);
            assert!(html.contains(&format!("<h1>{}</h1>", locale.text(title))));
            assert!(html.contains(locale.text(message)));
            assert!(html.contains(locale.text(Text::CloseTab)));
            assert!(
                html.contains(r#"rel="icon" type="image/png" href="data:image/png;base64,iVBOR"#)
            );
            assert!(html.contains(r#"<img src="data:image/png;base64,iVBOR"#));
            assert!(!html.contains("{{"));
            assert!(!html.contains("<script"));
            assert!(!html.contains("https://"));
        }
    }
}

#[tokio::test]
async fn loopback_is_ready_before_notification_and_does_not_reflect_callback_data() {
    // A valid code with no issued client ID fails after receiving the callback,
    // before a network request. It must not display a successful sign-in.
    for (query, error) in [
        (
            "error=access_denied&error_description=private",
            Error::Denied,
        ),
        ("code=private", Error::Callback),
    ] {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut flow = Flow::ChatGpt(Registration::new());
        let run = flow.authorize(|p| tx.send(p).unwrap(), Locale::Ru);
        let local_browser = async {
            let Progress::Waiting(url) = rx.recv().await.unwrap() else {
                panic!()
            };
            let url = url::Url::parse(&url).unwrap();
            let params: std::collections::HashMap<_, _> = url.query_pairs().collect();
            let redirect = url::Url::parse(&params["redirect_uri"]).unwrap();
            assert_eq!(redirect.host_str(), Some("127.0.0.1"));
            assert_eq!(redirect.path(), "/auth/callback");
            assert_ne!(params["state"], params["nonce"]);
            let addr = format!("127.0.0.1:{}", redirect.port().unwrap());
            for state in ["wrong", &params["state"]] {
                let mut stream = TcpStream::connect(&addr).await.unwrap();
                let req = request(&format!("state={state}&{query}")).replace(HOST, &addr);
                stream.write_all(req.as_bytes()).await.unwrap();
                let mut response = String::new();
                stream.read_to_string(&mut response).await.unwrap();
                assert!(!response.contains("private"));
                assert!(!response.contains(state));
                let (headers, body) = response.split_once("\r\n\r\n").unwrap();
                assert!(headers.contains("Content-Type: text/html; charset=utf-8"));
                assert!(headers.contains("Cache-Control: no-store"));
                assert!(headers.contains("Referrer-Policy: no-referrer"));
                assert!(headers.contains("default-src 'none'"));
                assert!(headers.contains(&format!("Content-Length: {}", body.len())));
                if state == "wrong" {
                    assert!(headers.starts_with("HTTP/1.1 400"));
                    assert!(body.is_empty());
                } else {
                    assert!(headers.starts_with("HTTP/1.1 200"));
                    assert_eq!(body, page(Locale::Ru, Some(error)));
                }
            }
        };
        let (result, ()) = timeout(Duration::from_secs(3), async {
            tokio::join!(run, local_browser)
        })
        .await
        .unwrap();
        assert!(matches!(result, Err(value) if value == error));
    }
}
