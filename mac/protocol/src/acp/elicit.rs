//! Standard ACP `elicitation/create` (form mode) projection into CodeConnect's `AskUserQuestion`
//! shape, plus provider-agnostic [`ReplyCodec`] encoding back to exact JSON-RPC replies.
//!
//! Zero per-provider coupling lives here: a provider's own interactive protocol uses [`ReplyCodec::Custom`] +
//! [`super::spec::AcpHooks::encode_custom_answers`], keeping every dialect isolated inside its own
//! `providers/<name>.rs` file.

use std::collections::{HashMap, HashSet};

use serde_json::{json, Map, Value};

use crate::host::{PermissionRequest, ASK_USER_QUESTION};
use crate::ws::QuestionAnswer;

use super::spec::{EncodeCustomAnswersFn, ProjectedInteraction, RpcError};

/// One choice inside an ACP form question.
#[derive(Debug, Clone, PartialEq)]
pub struct FormChoice {
    pub label: String,
    pub value: Value,
    pub is_other_sentinel: bool,
}

/// One projected field of an ACP `elicitation/create` form.
#[derive(Debug, Clone, PartialEq)]
pub struct FormFieldSpec {
    pub key: String,
    pub multi: bool,
    pub is_boolean: bool,
    /// True when the field accepts free-text `"Other"` answers via either `other_key` or inline
    /// string write-in.
    pub allow_other: bool,
    pub choices: Vec<FormChoice>,
    /// Optional companion free-text field paired with this question (e.g. `<key>__other`, `<key>_other`, `<key>_custom`).
    pub other_key: Option<String>,
    /// Sentinel choice value (e.g. `"other"`) written into `key` when `other_key` carries free text.
    pub other_sentinel_value: Option<Value>,
}

/// How an answered `AskUserQuestion` or permission card encodes back to the ACP agent's JSON-RPC reply.
#[derive(Debug, Clone, PartialEq)]
pub enum ReplyCodec {
    /// Standard `session/request_permission` with `(option_id, kind)` choices.
    Permission { options: Vec<(String, String)> },
    /// A form: standard ACP `elicitation/create` (`reply_key: "action"`) or a provider's own form request with its own
    /// reply key.
    AcpForm {
        fields: Vec<FormFieldSpec>,
        reply_key: &'static str,
        allow_inline_write_in: bool,
    },
    /// Single-select question piggybacked on `session/request_permission`, its choices the request's options.
    SinglePermissionOption {
        option_ids: Vec<String>,
        /// Optional explicit reject option selected on user decline (falls back to cancelled).
        reject_option_id: Option<String>,
    },
    /// Provider-isolated custom question codec: answers are encoded by the provider's
    /// `AcpHooks::encode_custom_answers` hook using `metadata`.
    Custom {
        metadata: Value,
        decline_reply: Value,
        cancel_reply: Value,
    },
}

impl ReplyCodec {
    /// Encode a human's structured `QuestionAnswer`s into the provider's exact JSON-RPC `result`.
    pub fn encode_answers(
        &self,
        answers: &[QuestionAnswer],
        custom_encoder: Option<EncodeCustomAnswersFn>,
    ) -> Result<Value, String> {
        match self {
            ReplyCodec::Permission { .. } => {
                Err("permission request cannot be answered with question answers".into())
            }
            ReplyCodec::AcpForm {
                fields,
                reply_key,
                allow_inline_write_in,
            } => {
                if answers.len() != fields.len() {
                    return Err(format!(
                        "expected {} form answer(s), got {}",
                        fields.len(),
                        answers.len()
                    ));
                }
                let mut content = Map::new();
                for (field, ans) in fields.iter().zip(answers) {
                    let other = ans
                        .other
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty());

                    if field.is_boolean {
                        if other.is_some() {
                            return Err("boolean question does not accept free-text Other".into());
                        }
                        if ans.selected.len() != 1 {
                            return Err("boolean question requires exactly one choice".into());
                        }
                        let idx = ans.selected[0];
                        let val = field
                            .choices
                            .get(idx as usize)
                            .map(|c| c.value.clone())
                            .ok_or("boolean choice out of range")?;
                        content.insert(field.key.clone(), val);
                        continue;
                    }

                    if field.multi {
                        let mut vals = Vec::new();
                        for &idx in &ans.selected {
                            let choice = field
                                .choices
                                .get(idx as usize)
                                .ok_or("multi-select choice out of range")?;
                            vals.push(choice.value.clone());
                        }
                        if let Some(other_text) = other {
                            if !field.allow_other {
                                return Err("form question does not accept free-text Other".into());
                            }
                            if let Some(ok) = &field.other_key {
                                content.insert(ok.clone(), Value::String(other_text.to_string()));
                                if let Some(sentinel) = &field.other_sentinel_value {
                                    if !vals.contains(sentinel) {
                                        vals.push(sentinel.clone());
                                    }
                                }
                            } else if *allow_inline_write_in {
                                vals.push(Value::String(other_text.to_string()));
                            } else {
                                return Err("form question does not accept free-text Other".into());
                            }
                        }
                        if vals.is_empty() && other.is_none() {
                            return Err("multi-select question requires at least one answer".into());
                        }
                        content.insert(field.key.clone(), Value::Array(vals));
                    } else if let Some(other_text) = other {
                        if !field.allow_other {
                            return Err("form question does not accept free-text Other".into());
                        }
                        if !ans.selected.is_empty() {
                            return Err(
                                "single-select question cannot combine a choice with Other".into(),
                            );
                        }
                        if let Some(ok) = &field.other_key {
                            content.insert(ok.clone(), Value::String(other_text.to_string()));
                            if let Some(sentinel) = &field.other_sentinel_value {
                                content.insert(field.key.clone(), sentinel.clone());
                            }
                        } else if *allow_inline_write_in {
                            content
                                .insert(field.key.clone(), Value::String(other_text.to_string()));
                        } else {
                            return Err("form question does not accept free-text Other".into());
                        }
                    } else {
                        if ans.selected.len() != 1 {
                            return Err("single-select question requires exactly one choice".into());
                        }
                        let idx = ans.selected[0];
                        let choice = field
                            .choices
                            .get(idx as usize)
                            .ok_or("single-select choice out of range")?;
                        content.insert(field.key.clone(), choice.value.clone());
                    }
                }
                let mut out = Map::new();
                out.insert((*reply_key).to_string(), Value::String("accept".into()));
                out.insert("content".into(), Value::Object(content));
                Ok(Value::Object(out))
            }
            ReplyCodec::SinglePermissionOption { option_ids, .. } => {
                if answers.len() != 1 {
                    return Err(format!(
                        "single-option question requires exactly 1 answer, got {}",
                        answers.len()
                    ));
                }
                let ans = &answers[0];
                if ans
                    .other
                    .as_deref()
                    .map(str::trim)
                    .is_some_and(|s| !s.is_empty())
                {
                    return Err("single-option question does not accept free-text Other".into());
                }
                if ans.selected.len() != 1 {
                    return Err("single-option question requires exactly one selection".into());
                }
                let option_id = option_ids
                    .get(ans.selected[0] as usize)
                    .ok_or("selected option out of range")?;
                Ok(json!({ "outcome": { "outcome": "selected", "optionId": option_id } }))
            }
            ReplyCodec::Custom { metadata, .. } => {
                let encoder =
                    custom_encoder.ok_or("provider has no custom question answer encoder")?;
                encoder(answers, metadata)
            }
        }
    }

    /// Encode an explicit user denial / decline (distinct from interrupt/stop cancellation).
    pub fn encode_decline(&self) -> Result<Value, String> {
        match self {
            ReplyCodec::Permission { options } => {
                let option_id = options
                    .iter()
                    .find(|(_, k)| k == "reject_once")
                    .map(|(oid, _)| oid)
                    .ok_or_else(|| "agent offered no reject_once".to_string())?;
                Ok(json!({ "outcome": { "outcome": "selected", "optionId": option_id } }))
            }
            ReplyCodec::AcpForm { reply_key, .. } => {
                let mut out = Map::new();
                out.insert((*reply_key).to_string(), Value::String("decline".into()));
                Ok(Value::Object(out))
            }
            ReplyCodec::SinglePermissionOption {
                reject_option_id: Some(oid),
                ..
            } => Ok(json!({ "outcome": { "outcome": "selected", "optionId": oid } })),
            ReplyCodec::SinglePermissionOption {
                reject_option_id: None,
                ..
            } => Ok(json!({ "outcome": { "outcome": "cancelled" } })),
            ReplyCodec::Custom { decline_reply, .. } => Ok(decline_reply.clone()),
        }
    }

    /// Encode a cancellation (turn interrupt or session stop) for any held interaction.
    pub fn encode_cancel(&self) -> Value {
        match self {
            ReplyCodec::Permission { .. } | ReplyCodec::SinglePermissionOption { .. } => {
                json!({ "outcome": { "outcome": "cancelled" } })
            }
            ReplyCodec::AcpForm { reply_key, .. } => {
                let mut out = Map::new();
                out.insert((*reply_key).to_string(), Value::String("cancel".into()));
                Value::Object(out)
            }
            ReplyCodec::Custom { cancel_reply, .. } => cancel_reply.clone(),
        }
    }
}

/// Fold runs of ASCII/Unicode whitespace into single spaces (matching `ccd/src/question.rs`).
pub fn fold_spaces(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Validate that every choice label is non-empty after trimming and unique after space-folding
/// (matching `ccd/src/question.rs` so no unanswerable card can ever be projected).
pub fn validate_unique_labels<'a, I: IntoIterator<Item = &'a str>>(
    labels: I,
    context: &str,
) -> Result<(), RpcError> {
    let mut seen = HashSet::new();
    for raw in labels {
        let folded = fold_spaces(raw);
        if folded.is_empty() {
            return Err(RpcError::invalid_params(format!(
                "{context} contains an empty option label"
            )));
        }
        if !seen.insert(folded) {
            return Err(RpcError::invalid_params(format!(
                "{context} contains duplicate option labels"
            )));
        }
    }
    Ok(())
}

/// Bounded depth cap for recursive JSON Schema secret inspection (fails closed above this depth).
const MAX_SECRET_SCHEMA_DEPTH: usize = 16;

/// Recursively detect any JSON Schema node requesting secret input (`writeOnly: true` or
/// `format: "password"` / `"secret"`, case-insensitive) anywhere inside `requestedSchema`
/// (root, `properties`, `items`, `allOf`/`oneOf`/`anyOf`, `additionalProperties`, `$defs`, etc.).
/// Fails closed (`true`) if nesting exceeds [`MAX_SECRET_SCHEMA_DEPTH`].
pub fn schema_requests_secret(params: &Value) -> bool {
    fn walk(value: &Value, depth: usize) -> bool {
        if depth > MAX_SECRET_SCHEMA_DEPTH {
            return true;
        }
        match value {
            Value::Object(map) => {
                for (k, v) in map {
                    if k.eq_ignore_ascii_case("writeOnly") && v.as_bool() == Some(true) {
                        return true;
                    }
                    if k.eq_ignore_ascii_case("format")
                        && v.as_str().is_some_and(|f| {
                            f.eq_ignore_ascii_case("password") || f.eq_ignore_ascii_case("secret")
                        })
                    {
                        return true;
                    }
                    if walk(v, depth + 1) {
                        return true;
                    }
                }
                false
            }
            Value::Array(arr) => arr.iter().any(|item| walk(item, depth + 1)),
            _ => false,
        }
    }
    match params.get("requestedSchema") {
        Some(schema) => walk(schema, 0),
        None => false,
    }
}

/// Project a single-select question piggybacked on ACP `session/request_permission` (a provider's hook recognises
/// which requests are questions) into an `AskUserQuestion` card (`allowOther: false`) with
/// [`ReplyCodec::SinglePermissionOption`].
///
/// Preserves verbatim wire `optionId` values (validating `!oid.trim().is_empty()` without mutating
/// the ID sent back on the wire) and enforces [`validate_unique_labels`].
pub fn project_permission_question(
    tool_use_id: &str,
    params: &Value,
    header: &str,
    default_question: &str,
    context: &str,
) -> Result<ProjectedInteraction, RpcError> {
    let tc = &params["toolCall"];
    let options = params
        .get("options")
        .and_then(Value::as_array)
        .ok_or_else(|| RpcError::invalid_params(format!("{context} missing options")))?;
    let mut option_ids = Vec::new();
    let mut labels = Vec::new();
    let mut reject_option_id = None;
    for opt in options {
        let Some(oid) = opt
            .get("optionId")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
        else {
            continue;
        };
        if reject_option_id.is_none()
            && opt.get("kind").and_then(Value::as_str) == Some("reject_once")
        {
            reject_option_id = Some(oid.to_string());
        }
        let label = opt
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| oid.trim());
        option_ids.push(oid.to_string());
        labels.push(label.to_string());
    }
    if option_ids.is_empty() {
        return Err(RpcError::invalid_params(format!(
            "{context} has no options"
        )));
    }
    validate_unique_labels(labels.iter().map(String::as_str), context)?;
    let ui_options: Vec<Value> = labels
        .into_iter()
        .map(|label| json!({ "label": label }))
        .collect();
    let title_text = tc
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let content_prompt = tc
        .get("content")
        .and_then(Value::as_array)
        .and_then(|blocks| {
            blocks.iter().find_map(|b| {
                super::common::content_text(b)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
        });
    let question = title_text.or(content_prompt).unwrap_or(default_question);
    Ok(ProjectedInteraction {
        request: PermissionRequest {
            tool_use_id: tool_use_id.to_string(),
            tool_name: ASK_USER_QUESTION.to_string(),
            input: json!({
                "questions": [{
                    "question": question,
                    "header": header,
                    "multiSelect": false,
                    "allowOther": false,
                    "options": ui_options,
                }]
            }),
            options: json!({}),
            tool_call_id: None,
        },
        codec: ReplyCodec::SinglePermissionOption {
            option_ids,
            reject_option_id,
        },
    })
}

/// Project a standard ACP `elicitation/create` (`mode == "form"` or omitted) into an
/// `AskUserQuestion` [`ProjectedInteraction`].
///
/// Pure free-text fields (zero choices) and schemas with blank/duplicate labels return `Err(-32602)`
/// so the agent cleanly falls back to asking in chat text rather than colliding with
/// `ccd/src/question.rs`.
pub fn project_acp_form(
    tool_use_id: &str,
    params: &Value,
    reply_key: &'static str,
    allow_inline_write_in: bool,
    strip_boilerplate: Option<&str>,
) -> Result<ProjectedInteraction, RpcError> {
    if let Some(mode_val) = params.get("mode").filter(|v| !v.is_null()) {
        let Some(mode) = mode_val.as_str() else {
            return Err(RpcError::invalid_params(
                "elicitation mode must be a string",
            ));
        };
        if mode != "form" {
            return Err(RpcError::invalid_params(format!(
                "unsupported elicitation mode: {mode}"
            )));
        }
    }
    let props = params
        .pointer("/requestedSchema/properties")
        .and_then(Value::as_object)
        .ok_or_else(|| {
            RpcError::invalid_params("elicitation form missing requestedSchema.properties")
        })?;

    let required_keys: HashSet<&str> = params
        .pointer("/requestedSchema/required")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();

    // Identify companion free-text fields (`<base>__other`, `<base>_other`, `<base>_custom`)
    // paired with non-boolean choice fields, borrowing `&str` directly from `props`.
    let mut companion_for: HashMap<&str, &str> = HashMap::new();
    let mut companion_keys: HashSet<&str> = HashSet::new();
    for (k, schema) in props {
        if schema.get("type").and_then(Value::as_str) != Some("string") {
            continue;
        }
        if schema.get("enum").is_some()
            || schema.get("oneOf").is_some()
            || schema.get("anyOf").is_some()
        {
            continue;
        }
        for suffix in ["__other", "_other", "_custom"] {
            if let Some(base) = k.strip_suffix(suffix) {
                if let Some(base_schema) = props.get(base) {
                    // Only pair with an actual choice field (never boolean or plain free-text
                    // string, preventing chained `x`, `x_other`, `x_other_custom` swallowing).
                    let base_type = base_schema
                        .get("type")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let base_has_choices = (base_type == "string"
                        && (base_schema.get("enum").is_some()
                            || base_schema.get("oneOf").is_some()
                            || base_schema.get("anyOf").is_some()))
                        || (base_type == "array"
                            && base_schema.get("items").is_some_and(|it| {
                                it.get("enum").is_some()
                                    || it.get("oneOf").is_some()
                                    || it.get("anyOf").is_some()
                            }));
                    if base_has_choices && !companion_for.contains_key(base) {
                        companion_for.insert(base, k.as_str());
                        companion_keys.insert(k.as_str());
                    }
                    break;
                }
            }
        }
    }

    let strip_trimmed = strip_boilerplate.map(str::trim).filter(|s| !s.is_empty());
    let form_message = params
        .get("message")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|m| !m.is_empty())
        .filter(|m| strip_trimmed != Some(*m));

    let visible_field_count = props.len().saturating_sub(companion_keys.len());
    let mut fields = Vec::new();
    let mut ui_questions = Vec::new();
    let mut seen_questions = HashSet::new();

    for (key, schema) in props {
        if companion_keys.contains(key.as_str()) {
            continue;
        }
        let other_key = companion_for.get(key.as_str()).map(|s| (*s).to_string());

        let title = schema
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                schema
                    .get("description")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            });
        // A lone untitled field asks the form's message; its key is then nothing the person reads, so it is no heading.
        let asks_the_message =
            title.is_none() && form_message.is_some() && visible_field_count == 1;
        let mut qtext = match (title, form_message) {
            (Some(t), _) => t.to_string(),
            (None, Some(m)) if visible_field_count == 1 => m.to_string(),
            (None, _) => key.clone(),
        };
        if !seen_questions.insert(fold_spaces(&qtext)) {
            qtext = format!("{qtext} ({key})");
            if !seen_questions.insert(fold_spaces(&qtext)) {
                return Err(RpcError::invalid_params(format!(
                    "elicitation form has duplicate question prompt: {qtext}"
                )));
            }
        }

        let schema_type = schema.get("type").and_then(Value::as_str).unwrap_or("");
        let (multi, is_boolean, value_is_string, choices) = if schema_type == "boolean" {
            (
                false,
                true,
                false,
                vec![
                    FormChoice {
                        label: "Yes".into(),
                        value: Value::Bool(true),
                        is_other_sentinel: false,
                    },
                    FormChoice {
                        label: "No".into(),
                        value: Value::Bool(false),
                        is_other_sentinel: false,
                    },
                ],
            )
        } else if schema_type == "array" {
            let items = schema.get("items").unwrap_or(&Value::Null);
            let parsed = extract_choices(items);
            let item_type = items.get("type").and_then(Value::as_str).unwrap_or("");
            let is_str = item_type == "string"
                || (item_type.is_empty() && parsed.iter().all(|c| c.value.is_string()));
            (true, false, is_str, parsed)
        } else {
            let parsed = extract_choices(schema);
            let is_str = schema_type == "string"
                || (schema_type.is_empty() && parsed.iter().all(|c| c.value.is_string()));
            (false, false, is_str, parsed)
        };

        if choices.is_empty() {
            return Err(RpcError::invalid_params(format!(
                "unsupported free-text elicitation field: {key}"
            )));
        }

        let allow_other =
            !is_boolean && (other_key.is_some() || (allow_inline_write_in && value_is_string));
        let other_sentinel_value = if other_key.is_some() {
            choices
                .iter()
                .find(|c| c.is_other_sentinel)
                .map(|c| c.value.clone())
        } else {
            None
        };
        if !multi
            && other_key.is_some()
            && other_sentinel_value.is_none()
            && required_keys.contains(key.as_str())
        {
            return Err(RpcError::invalid_params(format!(
                "required single-select field {key} with companion other lacks an Other sentinel"
            )));
        }

        let filtered_choices: Vec<FormChoice> = choices
            .into_iter()
            .filter(|c| !(c.is_other_sentinel && other_key.is_some()))
            .collect();
        if filtered_choices.is_empty() {
            return Err(RpcError::invalid_params(format!(
                "elicitation field has no selectable options: {key}"
            )));
        }
        validate_unique_labels(
            filtered_choices.iter().map(|c| c.label.as_str()),
            &format!("elicitation field {key}"),
        )?;

        let ui_options: Vec<Value> = filtered_choices
            .iter()
            .map(|c| json!({ "label": c.label }))
            .collect();

        let mut question = json!({
            "question": qtext,
            "multiSelect": multi,
            "allowOther": allow_other,
            "options": ui_options,
        });
        if !asks_the_message {
            question["header"] = key.clone().into();
        }
        ui_questions.push(question);
        fields.push(FormFieldSpec {
            key: key.clone(),
            multi,
            is_boolean,
            allow_other,
            choices: filtered_choices,
            other_key,
            other_sentinel_value,
        });
    }

    if fields.is_empty() {
        return Err(RpcError::invalid_params(
            "elicitation form has no supported fields",
        ));
    }

    Ok(ProjectedInteraction {
        request: PermissionRequest {
            tool_use_id: tool_use_id.to_string(),
            tool_name: ASK_USER_QUESTION.to_string(),
            input: json!({ "questions": ui_questions }),
            options: json!({}),
            tool_call_id: None,
        },
        codec: ReplyCodec::AcpForm {
            fields,
            reply_key,
            allow_inline_write_in,
        },
    })
}

fn is_other_sentinel_val(val: &Value) -> bool {
    val.as_str().is_some_and(|s| {
        matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "other" | "__other__" | "custom"
        )
    })
}

fn extract_choices(schema: &Value) -> Vec<FormChoice> {
    if let Some(one_of) = schema
        .get("oneOf")
        .or_else(|| schema.get("anyOf"))
        .and_then(Value::as_array)
    {
        let parsed: Vec<FormChoice> = one_of
            .iter()
            .filter_map(|item| {
                let val = item.get("const")?.clone();
                let label = item
                    .get("title")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| value_label(&val));
                let is_other_sentinel = is_other_sentinel_val(&val);
                Some(FormChoice {
                    label,
                    value: val,
                    is_other_sentinel,
                })
            })
            .collect();
        if !parsed.is_empty() {
            return parsed;
        }
    }
    if let Some(en) = schema.get("enum").and_then(Value::as_array) {
        let names = schema.get("enumNames").and_then(Value::as_array);
        return en
            .iter()
            .enumerate()
            .map(|(i, val)| {
                let label = names
                    .and_then(|arr| arr.get(i))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| value_label(val));
                let is_other_sentinel = is_other_sentinel_val(val);
                FormChoice {
                    label,
                    value: val.clone(),
                    is_other_sentinel,
                }
            })
            .collect();
    }
    Vec::new()
}

fn value_label(val: &Value) -> String {
    match val {
        Value::String(s) => s.trim().to_string(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ans(selected: Vec<u32>, other: Option<&str>) -> QuestionAnswer {
        QuestionAnswer {
            selected,
            other: other.map(str::to_string),
            notes: None,
        }
    }

    /// A form's one untitled field asks the form's own message: its key ("value") names nothing a person reads, and the
    /// card has no heading; a titled field keeps its key as the heading (OMP 19.4.1's write approval and question, as recorded).
    #[test]
    fn a_heading_is_drawn_only_from_a_field_the_person_is_shown() {
        let approval = json!({"message": "Allow tool: write\nPath: notes/new.txt\nContent:\nhi\n",
            "requestedSchema": {"type": "object", "properties": {"value": {"type": "string",
                "enum": ["Approve", "Approve write for this session", "Deny"]}}, "required": ["value"]}});
        let proj = project_acp_form("u/a", &approval, "action", false, None).unwrap();
        let question = &proj.request.input["questions"][0];
        assert_eq!(
            question["question"],
            "Allow tool: write\nPath: notes/new.txt\nContent:\nhi"
        );
        assert!(question.get("header").is_none(), "{question}");

        let colour = json!({"message": "Fill in the form", "requestedSchema": {"type": "object", "properties": {
            "colour": {"type": "string", "title": "Which colour do you prefer?",
                "oneOf": [{"const": "red", "title": "Red"}, {"const": "blue", "title": "Blue"}], "default": "red"},
            "colour__other": {"type": "string", "title": "Which colour do you prefer? \u{2014} Other",
                "description": "Your own answer instead"}}}});
        let proj = project_acp_form("u/c", &colour, "action", true, None).unwrap();
        assert_eq!(proj.request.input["questions"][0]["header"], "colour");
    }

    #[test]
    fn acp_form_single_select_with_other_companion_and_sentinel() {
        let params = json!({
            "mode": "form",
            "message": "Pick a DB",
            "requestedSchema": {
                "type": "object",
                "required": ["db"],
                "properties": {
                    "db": {
                        "type": "string",
                        "title": "Database?",
                        "oneOf": [
                            {"const": "pg", "title": "PostgreSQL"},
                            {"const": "sqlite", "title": "SQLite"},
                            {"const": "other", "title": "Other"}
                        ]
                    },
                    "db_other": { "type": "string" }
                }
            }
        });
        let proj = project_acp_form("u/1", &params, "action", false, None).unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["allowOther"], true);
        assert_eq!(
            proj.request.input["questions"][0]["options"]
                .as_array()
                .unwrap()
                .len(),
            2
        );

        let reply = proj
            .codec
            .encode_answers(&[ans(vec![0], None)], None)
            .unwrap();
        assert_eq!(reply, json!({"action": "accept", "content": {"db": "pg"}}));

        let other_reply = proj
            .codec
            .encode_answers(&[ans(vec![], Some("DuckDB"))], None)
            .unwrap();
        assert_eq!(
            other_reply,
            json!({"action": "accept", "content": {"db": "other", "db_other": "DuckDB"}})
        );

        // Decline vs cancel are distinct in ACP elicitation.
        assert_eq!(
            proj.codec.encode_decline().unwrap(),
            json!({"action": "decline"})
        );
        assert_eq!(proj.codec.encode_cancel(), json!({"action": "cancel"}));
    }

    #[test]
    fn multi_select_rejects_other_when_disallowed_and_encodes_inline_or_companion() {
        let strict_params = json!({
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "langs": {
                        "type": "array",
                        "title": "Languages",
                        "items": { "type": "string", "enum": ["rs", "swift"], "enumNames": ["Rust", "Swift"] }
                    }
                }
            }
        });
        let strict = project_acp_form("u/2", &strict_params, "action", false, None).unwrap();
        assert_eq!(strict.request.input["questions"][0]["allowOther"], false);
        assert!(strict
            .codec
            .encode_answers(&[ans(vec![], Some("Go"))], None)
            .is_err());

        let inline = project_acp_form("u/3", &strict_params, "action", true, None).unwrap();
        assert_eq!(inline.request.input["questions"][0]["allowOther"], true);
        assert_eq!(
            inline
                .codec
                .encode_answers(&[ans(vec![0], Some("Go"))], None)
                .unwrap(),
            json!({"action": "accept", "content": {"langs": ["rs", "Go"]}})
        );
    }

    #[test]
    fn boolean_fields_never_advertise_or_accept_other() {
        let params = json!({
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "proceed": { "type": "boolean", "title": "Proceed?" }
                }
            }
        });
        let proj = project_acp_form("u/4", &params, "outcome", true, None).unwrap();
        assert_eq!(proj.request.input["questions"][0]["allowOther"], false);
        assert_eq!(
            proj.codec
                .encode_answers(&[ans(vec![0], None)], None)
                .unwrap(),
            json!({"outcome": "accept", "content": {"proceed": true}})
        );
        assert!(proj
            .codec
            .encode_answers(&[ans(vec![], Some("maybe"))], None)
            .is_err());
    }

    #[test]
    fn anyof_companion_is_not_swallowed_and_blank_or_duplicate_labels_rejected() {
        // anyOf field named `<base>_other` is a choice field, NOT a free-text companion.
        let params = json!({
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "a": { "type": "string", "title": "A", "enum": ["x", "y"] },
                    "a_other": {
                        "type": "string",
                        "title": "A Other Choice",
                        "anyOf": [{"const": "1", "title": "One"}, {"const": "2", "title": "Two"}]
                    }
                }
            }
        });
        let proj = project_acp_form("u/5", &params, "action", false, None).unwrap();
        assert_eq!(proj.request.input["questions"].as_array().unwrap().len(), 2);

        // Duplicate space-folded labels fail closed with -32602.
        let dup = json!({
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "k": {
                        "type": "string",
                        "oneOf": [
                            {"const": "a", "title": "Run  it"},
                            {"const": "b", "title": "Run it"}
                        ]
                    }
                }
            }
        });
        assert_eq!(
            project_acp_form("u/6", &dup, "action", false, None)
                .unwrap_err()
                .code,
            -32602
        );

        // Non-string mode is rejected with -32602.
        let bad_mode = json!({ "mode": 123, "requestedSchema": { "properties": {} } });
        assert_eq!(
            project_acp_form("u/7", &bad_mode, "action", false, None)
                .unwrap_err()
                .code,
            -32602
        );
    }

    #[test]
    fn single_permission_option_and_custom_codec_roundtrip() {
        let single = ReplyCodec::SinglePermissionOption {
            option_ids: vec!["opt-a".into(), "opt-b".into()],
            reject_option_id: Some("opt-reject".into()),
        };
        assert_eq!(
            single.encode_answers(&[ans(vec![1], None)], None).unwrap(),
            json!({"outcome": {"outcome": "selected", "optionId": "opt-b"}})
        );
        assert!(single
            .encode_answers(&[ans(vec![], Some("hi"))], None)
            .is_err());
        assert_eq!(
            single.encode_decline().unwrap(),
            json!({"outcome": {"outcome": "selected", "optionId": "opt-reject"}})
        );
        assert_eq!(
            single.encode_cancel(),
            json!({"outcome": {"outcome": "cancelled"}})
        );

        fn custom_enc(answers: &[QuestionAnswer], meta: &Value) -> Result<Value, String> {
            Ok(json!({ "meta": meta, "count": answers.len() }))
        }
        let custom = ReplyCodec::Custom {
            metadata: json!({"k": 1}),
            decline_reply: json!({"outcome": "declined"}),
            cancel_reply: json!({"outcome": "cancelled"}),
        };
        assert_eq!(
            custom
                .encode_answers(&[ans(vec![0], None)], Some(custom_enc))
                .unwrap(),
            json!({"meta": {"k": 1}, "count": 1})
        );
        assert_eq!(
            custom.encode_decline().unwrap(),
            json!({"outcome": "declined"})
        );
        assert_eq!(custom.encode_cancel(), json!({"outcome": "cancelled"}));
    }

    #[test]
    fn free_text_only_form_is_rejected_cleanly() {
        let params = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": { "apiKey": { "type": "string", "title": "API Key" } }
            }
        });
        let err = project_acp_form("u/1", &params, "action", false, None).unwrap_err();
        assert_eq!(err.code, -32602);
    }
}
