use super::*;

#[test]
fn namespace_cache_breakpoint_marks_only_the_last_flattened_tool() {
    let body = Value::Object(
        APIResolver::new(
            APIResolverKind::AnthropicMessages,
            ResponseContext {
                request: json!({
                    "input": "hello",
                    "tools": [{
                        "type": "namespace", "name": "records",
                        "cache_control": {"type": "ephemeral", "ttl": "1h"},
                        "tools": [
                            {"type": "function", "name": "lookup", "parameters": {}},
                            {"type": "function", "name": "archive", "parameters": {}}
                        ]
                    }]
                }),
                ..ResponseContext::default()
            },
        )
        .build_body()
        .unwrap(),
    );

    let tools = body["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 2);
    assert_eq!(tools[0]["name"], "records__lookup");
    assert!(tools[0].get("cache_control").is_none());
    assert_eq!(tools[1]["name"], "records__archive");
    assert_eq!(
        tools[1]["cache_control"],
        json!({"type": "ephemeral", "ttl": "1h"})
    );
}

#[test]
fn preserves_breakpoints_on_tools_system_and_tool_results_in_wire_order() {
    let preserved_with_1h = Value::Object(APIResolver::new(
        APIResolverKind::AnthropicMessages,
        ResponseContext {
            model: "claude-sonnet-4-6".to_string(),
            request: json!({
                "tools": [
                    {
                        "type": "function",
                        "name": "lookup",
                        "parameters": {"type": "object"},
                        "cache_control": {"type": "ephemeral", "ttl": "1h"}
                    }
                ],
                "instructions": [
                    {"type": "text", "text": "Static prefix", "cache_control": {"type": "ephemeral", "ttl": "1h"}},
                    {"type": "text", "text": "Dynamic tail"}
                ],
                "input": [
                    {
                        "role": "user",
                        "content": [
                            {"type": "input_text", "text": "Long context", "cache_control": {"type": "ephemeral", "ttl": "1h"}}
                        ]
                    },
                    {
                        "type": "function_call",
                        "call_id": "call_1",
                        "name": "lookup",
                        "arguments": "{}"
                    },
                    {
                        "type": "function_call_output",
                        "call_id": "call_1",
                        "output": "result",
                        "cache_control": {"type": "ephemeral", "ttl": "5m"}
                    }
                ]
            }),
            ..ResponseContext::default()
        },
    )
    .build_body()
    .unwrap());
    assert_eq!(
        preserved_with_1h["tools"][0]["cache_control"],
        json!({"type": "ephemeral", "ttl": "1h"})
    );
    assert_eq!(
        preserved_with_1h["system"],
        json!([
            {"type": "text", "text": "Static prefix", "cache_control": {"type": "ephemeral", "ttl": "1h"}},
            {"type": "text", "text": "Dynamic tail"}
        ])
    );
    assert_eq!(
        preserved_with_1h["messages"][2]["content"][0]["cache_control"],
        json!({"type": "ephemeral", "ttl": "5m"})
    );
    assert_eq!(
        preserved_with_1h["messages"][0]["content"][0]["cache_control"],
        json!({"type": "ephemeral", "ttl": "1h"})
    );
}

#[test]
fn preserves_breakpoints_on_system_and_image_blocks() {
    let same_system_1h = Value::Object(APIResolver::new(
        APIResolverKind::AnthropicMessages,
        ResponseContext {
            model: "claude-sonnet-4-6".to_string(),
            request: json!({
                "system": [
                    {"type": "text", "text": "Long static", "cache_control": {"type": "ephemeral", "ttl": "1h"}}
                ],
                "input": [
                    {
                        "role": "user",
                        "content": [
                            {
                                "type": "input_image",
                                "image_url": "https://example.com/chart.png",
                                "cache_control": {"type": "ephemeral", "ttl": "1h"}
                            }
                        ]
                    }
                ]
            }),
            ..ResponseContext::default()
        },
    )
    .build_body()
    .unwrap());
    assert_eq!(
        same_system_1h["system"],
        json!([
            {"type": "text", "text": "Long static", "cache_control": {"type": "ephemeral", "ttl": "1h"}}
        ])
    );
    assert_eq!(
        same_system_1h["messages"][0]["content"][0]["cache_control"],
        json!({"type": "ephemeral", "ttl": "1h"})
    );
}
