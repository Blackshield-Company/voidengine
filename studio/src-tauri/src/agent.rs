//! Agent panel provider bridge (opt-in, no telemetry).
//!
//! One request shape for three provider families:
//! - `anthropic`: Anthropic-compatible Messages API (`POST {base}/v1/messages`, `x-api-key`).
//! - `openai`: OpenAI-compatible Chat Completions (`POST {base}/chat/completions`, `Authorization: Bearer`);
//!   covers Kimi, OpenRouter, vLLM, LM Studio, llama.cpp server and others.
//! - `local`: an OpenAI-compatible endpoint on the user's machine (e.g. `http://127.0.0.1:8080/v1`), no key.
//!
//! The API key is read from the environment variable the user names (`key_env`) at request time; it is
//! never stored, logged or returned. HTTP goes through the system `curl` (no TLS crates in the studio): the
//! body is written to a private temp file and the headers, key included, are passed on curl's stdin
//! (`-H @-`), so the key never appears in a process argument list. The model gets one tool,
//! `propose_edits`, and its answer is normalised to `{text, edits}`; the studio shows the edits as a diff
//! and applies them only when the user accepts.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};

#[derive(Debug, Clone, Deserialize)]
pub struct AgentRequest {
    pub provider: String, // anthropic | openai | local
    pub base_url: String,
    pub model: String,
    #[serde(default)]
    pub key_env: String,
    pub system: String,
    pub messages: Vec<Value>, // [{role: "user"|"assistant", content: "..."}]
    #[serde(default)]
    pub max_tokens: Option<u32>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct AgentReply {
    pub text: String,
    pub edits: Vec<Value>, // wire commands (docs/EDITOR-PROTOCOL.md) plus an optional "label"
    pub summary: String,
}

/// The single tool the model may call.
pub fn edits_tool_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "summary": {"type": "string", "description": "one line: what the edits do (becomes the undo label)"},
            "edits": {
                "type": "array",
                "description": "editor wire commands, applied in order as one undo step after the user accepts",
                "items": {
                    "type": "object",
                    "properties": {
                        "op": {"type": "string", "enum": ["create_node", "delete_node", "rename", "set_transform", "set_prop", "reparent"]},
                        "target": {"type": "integer"}, "parent": {"type": "integer"}, "name": {"type": "string"},
                        "key": {"type": "string"}, "vtype": {"type": "string", "enum": ["", "bool", "int", "float", "string", "vec3"]},
                        "b": {"type": "boolean"}, "i": {"type": "integer"}, "f": {"type": "number"}, "s": {"type": "string"},
                        "v": {"type": "array", "items": {"type": "number"}},
                        "pos": {"type": "array", "items": {"type": "number"}}, "rot_deg": {"type": "array", "items": {"type": "number"}},
                        "scale": {"type": "array", "items": {"type": "number"}}
                    },
                    "required": ["op"]
                }
            }
        },
        "required": ["summary", "edits"]
    })
}

fn local_http(base: &str) -> bool {
    let Some(rest) = base.strip_prefix("http://") else { return false };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let (host, port) = authority.rsplit_once(':').map_or((authority, ""), |(h, p)| (h, p));
    if host != "127.0.0.1" && host != "localhost" { return false }
    port.is_empty() || port.bytes().all(|b| b.is_ascii_digit())
}

/// Endpoint URL and JSON body for a provider.
pub fn build_request(r: &AgentRequest) -> Result<(String, Value), String> {
    let base = r.base_url.trim_end_matches('/');
    if !(base.starts_with("https://") || local_http(base)) {
        return Err("base URL must be https://, or http://127.0.0.1 / http://localhost for a local model".into());
    }
    let max_tokens = r.max_tokens.unwrap_or(2048);
    match r.provider.as_str() {
        "anthropic" => Ok((
            format!("{base}/v1/messages"),
            json!({
                "model": r.model, "max_tokens": max_tokens, "system": r.system, "messages": r.messages,
                "tools": [{"name": "propose_edits", "description": "Propose scene edits for the user to review", "input_schema": edits_tool_schema()}]
            }),
        )),
        "openai" | "local" => {
            let mut msgs = vec![json!({"role": "system", "content": r.system})];
            msgs.extend(r.messages.iter().cloned());
            Ok((
                format!("{base}/chat/completions"),
                json!({
                    "model": r.model, "max_tokens": max_tokens, "messages": msgs,
                    "tools": [{"type": "function", "function": {"name": "propose_edits", "description": "Propose scene edits for the user to review", "parameters": edits_tool_schema()}}]
                }),
            ))
        }
        p => Err(format!("unknown provider {p:?} (anthropic, openai or local)")),
    }
}

/// Header lines (curl -H @- format). The key value is only ever placed here.
pub fn headers(provider: &str, key: Option<&str>) -> Vec<String> {
    let mut h = vec!["Content-Type: application/json".to_string()];
    match (provider, key) {
        ("anthropic", Some(k)) => {
            h.push(format!("x-api-key: {k}"));
            h.push("anthropic-version: 2023-06-01".into());
        }
        ("anthropic", None) => h.push("anthropic-version: 2023-06-01".into()),
        (_, Some(k)) => h.push(format!("Authorization: Bearer {k}")),
        _ => {}
    }
    h
}

fn edits_from_input(input: &Value) -> (Vec<Value>, String) {
    let edits = input.get("edits").and_then(|e| e.as_array()).cloned().unwrap_or_default();
    let summary = input.get("summary").and_then(|s| s.as_str()).unwrap_or("").to_string();
    (edits, summary)
}

/// Normalises a provider response.
pub fn parse_reply(provider: &str, body: &Value) -> Result<AgentReply, String> {
    if let Some(e) = body.get("error") {
        let msg = e.get("message").and_then(|m| m.as_str()).map(str::to_string).unwrap_or_else(|| e.to_string());
        return Err(format!("provider error: {msg}"));
    }
    let mut reply = AgentReply { text: String::new(), edits: vec![], summary: String::new() };
    if provider == "anthropic" {
        for block in body.get("content").and_then(|c| c.as_array()).into_iter().flatten() {
            match block.get("type").and_then(|t| t.as_str()) {
                Some("text") => reply.text.push_str(block.get("text").and_then(|t| t.as_str()).unwrap_or("")),
                Some("tool_use") if block.get("name").and_then(|n| n.as_str()) == Some("propose_edits") => {
                    let (e, s) = edits_from_input(block.get("input").unwrap_or(&Value::Null));
                    reply.edits.extend(e);
                    reply.summary = s;
                }
                _ => {}
            }
        }
        return Ok(reply);
    }
    let msg = body.pointer("/choices/0/message").ok_or("response has no choices[0].message")?;
    reply.text = msg.get("content").and_then(|c| c.as_str()).unwrap_or("").to_string();
    for call in msg.get("tool_calls").and_then(|c| c.as_array()).into_iter().flatten() {
        if call.pointer("/function/name").and_then(|n| n.as_str()) != Some("propose_edits") {
            continue;
        }
        let args = call.pointer("/function/arguments").cloned().unwrap_or(Value::Null);
        let input = match args {
            Value::String(s) => serde_json::from_str(&s).map_err(|e| format!("tool arguments are not JSON: {e}"))?,
            v => v,
        };
        let (e, s) = edits_from_input(&input);
        reply.edits.extend(e);
        reply.summary = s;
    }
    Ok(reply)
}

fn env_name_ok(name: &str) -> bool {
    !name.is_empty() && name.len() < 128 && name.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
}

#[tauri::command]
pub async fn agent_request(request: AgentRequest) -> Result<AgentReply, String> {
    let (url, body) = build_request(&request)?;
    let key = if request.provider == "local" && request.key_env.is_empty() {
        None
    } else {
        if !env_name_ok(&request.key_env) {
            return Err("name the environment variable that holds the key (e.g. ANTHROPIC_API_KEY)".into());
        }
        match std::env::var(&request.key_env) {
            Ok(k) if !k.is_empty() => Some(k),
            _ if request.provider == "local" => None,
            _ => return Err(format!("environment variable {} is not set", request.key_env)),
        }
    };
    let provider = request.provider.clone();
    tauri::async_runtime::spawn_blocking(move || -> Result<AgentReply, String> {
        let dir = std::env::temp_dir();
        let path = dir.join(format!("voidengine-agent-{}.json", std::process::id()));
        {
            let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).open(&path).map_err(|e| e.to_string())?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
            }
            f.write_all(body.to_string().as_bytes()).map_err(|e| e.to_string())?;
        }
        let mut child = Command::new("curl")
            .args(["-sS", "--max-time", "120", "-X", "POST", "-H", "@-", "--data-binary"])
            .arg(format!("@{}", path.display()))
            .arg(&url)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("cannot run curl: {e}"))?;
        {
            let mut stdin = child.stdin.take().ok_or("no stdin")?;
            for h in headers(&provider, key.as_deref()) {
                writeln!(stdin, "{h}").map_err(|e| e.to_string())?;
            }
        }
        let out = child.wait_with_output().map_err(|e| e.to_string())?;
        let _ = std::fs::remove_file(&path);
        if !out.status.success() {
            return Err(format!("request failed: {}", String::from_utf8_lossy(&out.stderr).trim()));
        }
        let v: Value = serde_json::from_slice(&out.stdout).map_err(|e| format!("response is not JSON: {e}"))?;
        parse_reply(&provider, &v)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(provider: &str, base: &str) -> AgentRequest {
        AgentRequest {
            provider: provider.into(),
            base_url: base.into(),
            model: "m".into(),
            key_env: String::new(),
            system: "sys".into(),
            messages: vec![json!({"role": "user", "content": "add a crate"})],
            max_tokens: None,
        }
    }

    #[test]
    fn builds_both_request_shapes() {
        let (u, b) = build_request(&req("anthropic", "https://api.example.com/")).unwrap();
        assert_eq!(u, "https://api.example.com/v1/messages");
        assert_eq!(b["system"], "sys");
        assert_eq!(b["tools"][0]["name"], "propose_edits");
        let (u, b) = build_request(&req("openai", "https://api.example.com/v1")).unwrap();
        assert_eq!(u, "https://api.example.com/v1/chat/completions");
        assert_eq!(b["messages"][0]["role"], "system");
        assert_eq!(b["tools"][0]["function"]["name"], "propose_edits");
        assert!(build_request(&req("local", "http://127.0.0.1:8080/v1")).is_ok());
        assert!(build_request(&req("local", "http://localhost:8080/v1")).is_ok());
        for hostile in [
            "http://127.0.0.1@evil.example/v1",
            "http://localhost.evil.example/v1",
            "http://127.0.0.1.evil.example/v1",
            "http://localhost:bad/v1",
        ] {
            assert!(build_request(&req("local", hostile)).is_err(), "accepted {hostile}");
        }
        assert!(build_request(&req("openai", "http://example.com")).is_err(), "plain http off the machine refused");
        assert!(build_request(&req("x", "https://a")).is_err());
    }

    #[test]
    fn key_only_in_headers() {
        let h = headers("anthropic", Some("k1"));
        assert!(h.contains(&"x-api-key: k1".to_string()));
        let h = headers("openai", Some("k2"));
        assert!(h.contains(&"Authorization: Bearer k2".to_string()));
        assert_eq!(headers("local", None), vec!["Content-Type: application/json".to_string()]);
        assert!(env_name_ok("OPENAI_API_KEY") && !env_name_ok("a b") && !env_name_ok("$(x)"));
    }

    #[test]
    fn parses_both_reply_shapes() {
        let a = json!({"content": [{"type": "text", "text": "Adding it."},
            {"type": "tool_use", "name": "propose_edits", "input": {"summary": "Add crate", "edits": [{"op": "create_node", "name": "Crate"}]}}]});
        let r = parse_reply("anthropic", &a).unwrap();
        assert_eq!(r.text, "Adding it.");
        assert_eq!(r.summary, "Add crate");
        assert_eq!(r.edits.len(), 1);
        let o = json!({"choices": [{"message": {"content": null, "tool_calls": [{"type": "function", "function": {"name": "propose_edits",
            "arguments": "{\"summary\":\"Sun lower\",\"edits\":[{\"op\":\"set_prop\",\"target\":1,\"key\":\"exposure\",\"vtype\":\"float\",\"f\":0.9}]}"}}]}}]});
        let r = parse_reply("openai", &o).unwrap();
        assert_eq!(r.summary, "Sun lower");
        assert_eq!(r.edits[0]["key"], "exposure");
        assert!(parse_reply("openai", &json!({"error": {"message": "bad key"}})).unwrap_err().contains("bad key"));
    }
}
