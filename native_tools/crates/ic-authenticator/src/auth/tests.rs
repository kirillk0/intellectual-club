use super::*;
use serde_json::json;

#[test]
fn codex_exports_only_the_original_refresh_token_string() {
    let tokens =
        json!({"access_token":"unused", "refresh_token":"plain+string=", "id_token":"unused"});
    assert_eq!(codex_import(&tokens).unwrap().as_str(), "plain+string=");
    for tokens in [
        json!({}),
        json!({"refresh_token":0}),
        json!({"refresh_token":"x\ny"}),
    ] {
        assert!(matches!(codex_import(&tokens), Err(Error::MissingRefresh)));
    }
}
