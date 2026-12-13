// Pairing codes with scopes: who may make which code, what the device it pairs gets, and that a
// code pairs once. Each test runs its own scratch server.
mod support;

use serde_json::{Value, json};
use support::*;

async fn make_code(server: &Server, token: &str, body: Option<Value>) -> (u16, Value) {
    let mut request = reqwest::Client::new()
        .post(format!("{}/api/pairing-codes", server.url()))
        .bearer_auth(token);
    if let Some(body) = body {
        request = request.json(&body);
    }
    let response = request.send().await.unwrap();
    let status = response.status().as_u16();
    (status, response.json().await.unwrap_or(Value::Null))
}

async fn pair(server: &Server, code: &str) -> (u16, Value) {
    let response = reqwest::Client::new()
        .post(format!("{}/api/pair", server.url()))
        .json(&json!({"code": code, "name": "Atrium on a test Mac"}))
        .send()
        .await
        .unwrap();
    let status = response.status().as_u16();
    (status, response.json().await.unwrap_or(Value::Null))
}

async fn scopes_of(server: &Server, token: &str) -> Value {
    server.api(token, "GET", "/identity", None).await["scopes"].clone()
}

#[tokio::test]
async fn a_token_hands_on_the_scopes_it_holds_and_never_more() {
    let server = Server::start().await;
    let read_write = server.token("owner", "read,write");

    // Without scopes a code pairs a full device, so it still needs approve.
    assert_eq!(make_code(&server, &read_write, None).await.0, 403);
    let (status, _) = make_code(
        &server,
        &read_write,
        Some(json!({"scopes": ["read", "write", "approve"]})),
    )
    .await;
    assert_eq!(status, 403);

    let (status, made) = make_code(
        &server,
        &read_write,
        Some(json!({"scopes": ["write", "read", "read"]})),
    )
    .await;
    assert_eq!(status, 200, "{made}");
    assert_eq!(made["scopes"], json!(["read", "write"]));
    let code = made["code"].as_str().unwrap().to_owned();

    let (status, paired) = pair(&server, &code.to_lowercase()).await;
    assert_eq!(status, 200, "{paired}");
    assert_eq!(paired["scopes"], json!(["read", "write"]));
    let device = paired["token"].as_str().unwrap().to_owned();
    assert_eq!(scopes_of(&server, &device).await, json!(["read", "write"]));

    // The paired device can pass on what it has, and nothing else.
    assert_eq!(make_code(&server, &device, None).await.0, 403);
    let (status, _) = make_code(
        &server,
        &device,
        Some(json!({"scopes": ["read", "write", "propose"]})),
    )
    .await;
    assert_eq!(status, 403);
    let (status, next) =
        make_code(&server, &device, Some(json!({"scopes": ["read", "write"]}))).await;
    assert_eq!(status, 200, "{next}");

    // The code was used up.
    assert_eq!(pair(&server, &code).await.0, 400);
}

#[tokio::test]
async fn a_code_without_scopes_pairs_a_full_device_and_odd_scopes_are_refused() {
    let server = Server::start().await;
    let (status, made) = make_code(&server, &server.owner, None).await;
    assert_eq!(status, 200, "{made}");
    assert_eq!(
        made["scopes"],
        json!(["read", "write", "propose", "approve"])
    );
    let (_, paired) = pair(&server, made["code"].as_str().unwrap()).await;
    let device = paired["token"].as_str().unwrap().to_owned();
    assert_eq!(
        scopes_of(&server, &device).await,
        json!(["read", "write", "propose", "approve"])
    );

    for scopes in [
        json!([]),
        json!(["report"]),
        json!(["telegram"]),
        json!(["read", "admin"]),
    ] {
        let (status, _) = make_code(&server, &server.owner, Some(json!({"scopes": scopes}))).await;
        assert_eq!(status, 400, "{scopes}");
    }
    let (status, _) = make_code(
        &server,
        &server.owner,
        Some(json!({"scopes": ["read"], "name": "x"})),
    )
    .await;
    assert_eq!(status, 400);

    // No agent makes a code, also not for scopes it holds.
    let agent = server.token("helper", "read,write");
    let (status, _) = make_code(&server, &agent, Some(json!({"scopes": ["read"]}))).await;
    assert_eq!(status, 403);
}

#[tokio::test]
async fn a_code_pairs_once_also_when_two_devices_send_it_at_once() {
    let server = Server::start().await;
    let (_, made) = make_code(
        &server,
        &server.owner,
        Some(json!({"scopes": ["read", "write"]})),
    )
    .await;
    let code = made["code"].as_str().unwrap();
    let (first, second) = tokio::join!(pair(&server, code), pair(&server, code));
    let mut statuses = [first.0, second.0];
    statuses.sort();
    assert_eq!(statuses, [200, 400]);
    let devices = server.admin(&["list-devices"]);
    assert_eq!(devices.as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn the_command_line_makes_a_code_for_the_scopes_it_is_given() {
    let server = Server::start().await;
    let made = server.admin(&["pairing-code", "--scopes", "read, write"]);
    assert_eq!(made["scopes"], json!(["read", "write"]));
    let (_, paired) = pair(&server, made["code"].as_str().unwrap()).await;
    let device = paired["token"].as_str().unwrap().to_owned();
    assert_eq!(scopes_of(&server, &device).await, json!(["read", "write"]));

    let full = server.admin(&["pairing-code"]);
    assert_eq!(
        full["scopes"],
        json!(["read", "write", "propose", "approve"])
    );

    let refused = std::process::Command::new(BIN)
        .args(["pairing-code", "--scopes", "report"])
        .env(
            "DATABASE_URL",
            format!("sqlite://{}/pendenz.db", server.dir.display()),
        )
        .env("RUST_LOG", "warn")
        .output()
        .unwrap();
    assert!(!refused.status.success());
}

async fn make_code_raw(server: &Server, token: &str, body: &'static str) -> (u16, Value) {
    // No Content-Type: the body counts all the same.
    let response = reqwest::Client::new()
        .post(format!("{}/api/pairing-codes", server.url()))
        .bearer_auth(token)
        .body(body)
        .send()
        .await
        .unwrap();
    let status = response.status().as_u16();
    (status, response.json().await.unwrap_or(Value::Null))
}

#[tokio::test]
async fn a_code_without_scopes_needs_every_device_scope() {
    let server = Server::start().await;
    for scopes in ["approve", "read,write,approve"] {
        let token = server.token("owner", scopes);
        assert_eq!(make_code(&server, &token, None).await.0, 403, "{scopes}");
    }
}

#[tokio::test]
async fn a_body_that_is_not_understood_never_makes_a_full_code() {
    let server = Server::start().await;
    let (status, made) = make_code_raw(&server, &server.owner, r#"{"scopes": ["read"]}"#).await;
    assert_eq!(status, 200, "{made}");
    assert_eq!(made["scopes"], json!(["read"]));
    for body in [
        r#"{"scopes": null}"#,
        "{}",
        "null",
        "nonsense",
        r#"{"scopes": "read"}"#,
        r#"[["read"]]"#,
    ] {
        assert_eq!(
            make_code_raw(&server, &server.owner, body).await.0,
            400,
            "{body}"
        );
    }
}

#[tokio::test]
async fn a_code_pairs_only_while_the_token_that_made_it_works() {
    let server = Server::start().await;
    let issued = server.admin(&[
        "issue-token",
        "--actor",
        "owner",
        "--label",
        "for a while",
        "--scopes",
        "read,write",
        "--days",
        "1",
    ]);
    let token = issued["token"].as_str().unwrap();
    let (_, made) = make_code(&server, token, Some(json!({"scopes": ["read", "write"]}))).await;
    let code = made["code"].as_str().unwrap().to_owned();
    server.admin(&["revoke-token", issued["id"].as_str().unwrap()]);
    assert_eq!(pair(&server, &code).await.0, 400);
    assert!(
        server
            .admin(&["list-devices"])
            .as_array()
            .unwrap()
            .is_empty()
    );
}
