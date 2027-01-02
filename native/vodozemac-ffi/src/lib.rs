// Thin C ABI over vodozemac for Elephano (Uno/C#).
//
// One entry point: elephano_crypto_call(request_json) -> response_json.
// Stateless by design: Olm account/session and Megolm inbound session
// state travels as vodozemac encrypted pickles (pickle_key supplied by
// the caller, who owns at-rest protection of that key). The only
// in-process state is short-lived SAS verification objects, whose
// ephemeral secret vodozemac does not export.
//
// No hand-rolled Olm/Megolm/SAS/PkEncryption here: every operation is
// a direct vodozemac call. Errors are category strings only; key
// material and plaintext never appear in error messages.

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::Mutex;

use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine};
use serde_json::{json, Map, Value};
use vodozemac::megolm::{
    ExportedSessionKey, GroupSession, GroupSessionPickle, InboundGroupSession,
    InboundGroupSessionPickle, MegolmMessage, SessionConfig as MegolmConfig, SessionKey,
};
use vodozemac::olm::{
    Account, AccountPickle, OlmMessage, PreKeyMessage, Session, SessionConfig as OlmConfig,
    SessionPickle,
};
use vodozemac::pk_encryption::{Message as PkMessage, PkDecryption, PkEncryption};
use vodozemac::sas::{EstablishedSas, Mac, Sas};
use vodozemac::{
    Curve25519PublicKey, Curve25519SecretKey, Ed25519PublicKey, Ed25519SecretKey,
    Ed25519Signature,
};

fn b64e(bytes: &[u8]) -> String {
    STANDARD_NO_PAD.encode(bytes)
}

fn b64d(s: &str) -> Result<Vec<u8>, String> {
    // Matrix uses unpadded standard base64; accept padded and
    // base64url spellings too so one decoder serves every field.
    let cleaned: String = s
        .trim()
        .trim_end_matches('=')
        .replace('-', "+")
        .replace('_', "/");
    STANDARD_NO_PAD
        .decode(&cleaned)
        .map_err(|_| "invalid base64".to_string())
}

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, String> {
    v.get(key).ok_or_else(|| format!("missing field: {key}"))
}

fn req_str<'a>(v: &'a Value, key: &str) -> Result<&'a str, String> {
    field(v, key)?
        .as_str()
        .ok_or_else(|| format!("field not a string: {key}"))
}

fn pickle_key(v: &Value) -> Result<[u8; 32], String> {
    let bytes = b64d(req_str(v, "pickle_key")?)?;
    bytes
        .try_into()
        .map_err(|_| "pickle_key must be 32 bytes".to_string())
}

fn load_account(v: &Value) -> Result<(Account, [u8; 32]), String> {
    let key = pickle_key(v)?;
    let pickle = AccountPickle::from_encrypted(req_str(v, "account_pickle")?, &key)
        .map_err(|_| "account pickle decrypt failed".to_string())?;
    Ok((pickle.into(), key))
}

fn account_json(account: &Account, key: &[u8; 32]) -> Value {
    json!({
        "account_pickle": account.pickle().encrypt(key),
        "ed25519": account.ed25519_key().to_base64(),
        "curve25519": account.curve25519_key().to_base64(),
    })
}

fn secret32(v: &Value, key: &str) -> Result<[u8; 32], String> {
    b64d(req_str(v, key)?)?
        .try_into()
        .map_err(|_| format!("{key} must be 32 bytes"))
}

enum SasState {
    Pending(Sas),
    Established(EstablishedSas),
}

static SAS: Mutex<Option<HashMap<String, SasState>>> = Mutex::new(None);
static SAS_SEQ: Mutex<u64> = Mutex::new(0);

fn sas_map() -> std::sync::MutexGuard<'static, Option<HashMap<String, SasState>>> {
    let mut guard = SAS.lock().unwrap_or_else(|e| e.into_inner());
    if guard.is_none() {
        *guard = Some(HashMap::new());
    }
    guard
}

fn call(req: &Value) -> Result<Value, String> {
    let op = req_str(req, "op")?;
    match op {
        "version" => Ok(json!({
            "vodozemac": "0.12.0",
            "ffi": env!("CARGO_PKG_VERSION"),
        })),
        "account_new" => {
            let key = pickle_key(req)?;
            let account = Account::new();
            Ok(account_json(&account, &key))
        }
        "account_keys" => {
            let (account, key) = load_account(req)?;
            Ok(account_json(&account, &key))
        }
        "account_sign" => {
            let (account, _key) = load_account(req)?;
            let message = b64d(req_str(req, "message")?)?;
            Ok(json!({ "signature": account.sign(&message).to_base64() }))
        }
        // Generate one-time keys (and a fresh fallback key when asked).
        // Caller persists the returned pickle BEFORE uploading, uploads,
        // then calls account_mark_published and persists that pickle.
        "account_generate_keys" => {
            let (mut account, key) = load_account(req)?;
            let count = field(req, "one_time_count")?
                .as_u64()
                .ok_or("one_time_count not a number")? as usize;
            if count > 0 {
                account.generate_one_time_keys(count.min(100));
            }
            if req.get("fallback").and_then(Value::as_bool) == Some(true) {
                account.generate_fallback_key();
            }
            let mut otks = Map::new();
            for (id, k) in account.one_time_keys() {
                otks.insert(id.to_base64(), json!(k.to_base64()));
            }
            let mut fallback = Map::new();
            for (id, k) in account.fallback_key() {
                fallback.insert(id.to_base64(), json!(k.to_base64()));
            }
            let mut out = account_json(&account, &key);
            out["one_time_keys"] = Value::Object(otks);
            out["fallback_keys"] = Value::Object(fallback);
            out["stored_one_time_keys"] = json!(account.stored_one_time_key_count());
            Ok(out)
        }
        "account_mark_published" => {
            let (mut account, key) = load_account(req)?;
            account.mark_keys_as_published();
            Ok(account_json(&account, &key))
        }
        // Decrypt one Olm to-device message. `sessions` are the stored
        // session pickles for this sender curve25519 key; each is tried
        // (a failed try does not mutate the stored pickle). A pre-key
        // message no session accepts creates a new inbound session,
        // consuming the one-time key in the account pickle.
        "olm_decrypt" => {
            let (mut account, key) = load_account(req)?;
            let sender_key = Curve25519PublicKey::from_base64(req_str(req, "sender_key")?)
                .map_err(|_| "invalid sender_key".to_string())?;
            let msg_type = field(req, "message_type")?
                .as_u64()
                .ok_or("message_type not a number")? as usize;
            let ciphertext = b64d(req_str(req, "ciphertext")?)?;
            let message = OlmMessage::from_parts(msg_type, &ciphertext)
                .map_err(|_| "invalid olm message".to_string())?;
            let sessions = req
                .get("sessions")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            for (index, pickle) in sessions.iter().enumerate() {
                let Some(pickle) = pickle.as_str() else { continue };
                let Ok(pickle) = SessionPickle::from_encrypted(pickle, &key) else {
                    continue;
                };
                let mut session = Session::from_pickle(pickle);
                if let Ok(plaintext) = session.decrypt(&message) {
                    return Ok(json!({
                        "plaintext": b64e(&plaintext),
                        "session_index": index,
                        "session_pickle": session.pickle().encrypt(&key),
                        "session_id": session.session_id(),
                        "account_pickle": account.pickle().encrypt(&key),
                    }));
                }
            }
            if msg_type != 0 {
                return Err("no olm session decrypts this message".to_string());
            }
            let pre_key = PreKeyMessage::from_bytes(&ciphertext)
                .map_err(|_| "invalid pre-key message".to_string())?;
            let result = account
                .create_inbound_session(OlmConfig::version_1(), sender_key, &pre_key)
                .map_err(|e| format!("olm inbound session failed: {e}"))?;
            Ok(json!({
                "plaintext": b64e(&result.plaintext),
                "session_index": -1,
                "session_pickle": result.session.pickle().encrypt(&key),
                "session_id": result.session.session_id(),
                "account_pickle": account.pickle().encrypt(&key),
            }))
        }
        // Encrypt one Olm to-device message, creating an outbound
        // session from the recipient's claimed one-time key when no
        // session pickle is supplied.
        "olm_encrypt" => {
            let (account, key) = load_account(req)?;
            let mut session = match req.get("session_pickle").and_then(Value::as_str) {
                Some(pickle) => Session::from_pickle(
                    SessionPickle::from_encrypted(pickle, &key)
                        .map_err(|_| "session pickle decrypt failed".to_string())?,
                ),
                None => {
                    let identity =
                        Curve25519PublicKey::from_base64(req_str(req, "recipient_key")?)
                            .map_err(|_| "invalid recipient_key".to_string())?;
                    let otk = Curve25519PublicKey::from_base64(req_str(req, "one_time_key")?)
                        .map_err(|_| "invalid one_time_key".to_string())?;
                    account
                        .create_outbound_session(OlmConfig::version_1(), identity, otk)
                        .map_err(|e| format!("olm outbound session failed: {e}"))?
                }
            };
            let plaintext = b64d(req_str(req, "plaintext")?)?;
            let message = session
                .encrypt(&plaintext)
                .map_err(|e| format!("olm encrypt failed: {e}"))?;
            let (msg_type, bytes) = message.to_parts();
            Ok(json!({
                "message_type": msg_type,
                "ciphertext": b64e(&bytes),
                "session_pickle": session.pickle().encrypt(&key),
                "session_id": session.session_id(),
            }))
        }
        // Import a Megolm session: `exported` distinguishes an exported
        // session key (forwarded / key backup) from a live session key
        // (m.room_key).
        "megolm_import" => {
            let key = pickle_key(req)?;
            let session_key = req_str(req, "session_key")?;
            let session = if req.get("exported").and_then(Value::as_bool) == Some(true) {
                let exported = ExportedSessionKey::from_base64(session_key)
                    .map_err(|_| "invalid exported session key".to_string())?;
                InboundGroupSession::import(&exported, MegolmConfig::version_1())
            } else {
                let live = SessionKey::from_base64(session_key)
                    .map_err(|_| "invalid session key".to_string())?;
                InboundGroupSession::new(&live, MegolmConfig::version_1())
            };
            Ok(json!({
                "session_id": session.session_id(),
                "pickle": session.pickle().encrypt(&key),
                "first_known_index": session.first_known_index(),
            }))
        }
        // Merge check for an already-known session id: import and let
        // vodozemac pick the earlier ratchet. Returns the pickle to keep.
        "megolm_merge" => {
            let key = pickle_key(req)?;
            let mut existing = InboundGroupSession::from_pickle(
                InboundGroupSessionPickle::from_encrypted(req_str(req, "pickle")?, &key)
                    .map_err(|_| "megolm pickle decrypt failed".to_string())?,
            );
            let session_key = req_str(req, "session_key")?;
            let mut incoming = if req.get("exported").and_then(Value::as_bool) == Some(true) {
                let exported = ExportedSessionKey::from_base64(session_key)
                    .map_err(|_| "invalid exported session key".to_string())?;
                InboundGroupSession::import(&exported, MegolmConfig::version_1())
            } else {
                let live = SessionKey::from_base64(session_key)
                    .map_err(|_| "invalid session key".to_string())?;
                InboundGroupSession::new(&live, MegolmConfig::version_1())
            };
            if existing.session_id() != incoming.session_id() {
                return Err("megolm session id mismatch".to_string());
            }
            let merged = existing.merge(&mut incoming);
            let keep = merged.unwrap_or(existing);
            Ok(json!({
                "session_id": keep.session_id(),
                "pickle": keep.pickle().encrypt(&key),
                "first_known_index": keep.first_known_index(),
            }))
        }
        "megolm_decrypt" => {
            let key = pickle_key(req)?;
            let mut session = InboundGroupSession::from_pickle(
                InboundGroupSessionPickle::from_encrypted(req_str(req, "pickle")?, &key)
                    .map_err(|_| "megolm pickle decrypt failed".to_string())?,
            );
            let message = MegolmMessage::from_base64(req_str(req, "ciphertext")?)
                .map_err(|_| "invalid megolm message".to_string())?;
            let decrypted = session
                .decrypt(&message)
                .map_err(|e| format!("megolm decrypt failed: {e}"))?;
            Ok(json!({
                "plaintext": b64e(&decrypted.plaintext),
                "message_index": decrypted.message_index,
                "pickle": session.pickle().encrypt(&key),
            }))
        }
        "megolm_export" => {
            let key = pickle_key(req)?;
            let session = InboundGroupSession::from_pickle(
                InboundGroupSessionPickle::from_encrypted(req_str(req, "pickle")?, &key)
                    .map_err(|_| "megolm pickle decrypt failed".to_string())?,
            );
            Ok(json!({
                "session_id": session.session_id(),
                "exported_key": session.export_at_first_known_index().to_base64(),
                "first_known_index": session.first_known_index(),
            }))
        }
        // Outbound Megolm (tests; room sending stays disabled in the
        // client, this exists so round-trips are provable).
        "megolm_create" => {
            let key = pickle_key(req)?;
            let session = GroupSession::new(MegolmConfig::version_1());
            Ok(json!({
                "session_id": session.session_id(),
                "session_key": session.session_key().to_base64(),
                "pickle": session.pickle().encrypt(&key),
            }))
        }
        "megolm_encrypt" => {
            let key = pickle_key(req)?;
            let mut session = GroupSession::from_pickle(
                GroupSessionPickle::from_encrypted(req_str(req, "pickle")?, &key)
                    .map_err(|_| "megolm pickle decrypt failed".to_string())?,
            );
            let plaintext = b64d(req_str(req, "plaintext")?)?;
            let message = session.encrypt(&plaintext);
            Ok(json!({
                "ciphertext": message.to_base64(),
                "pickle": session.pickle().encrypt(&key),
            }))
        }
        "pk_new" => {
            let decryption = PkDecryption::new();
            Ok(json!({
                "secret_key": b64e(decryption.secret_key().to_bytes().as_slice()),
                "public_key": decryption.public_key().to_base64(),
            }))
        }
        "pk_public" => {
            let secret = Curve25519SecretKey::from_slice(&secret32(req, "secret_key")?);
            Ok(json!({
                "public_key": Curve25519PublicKey::from(&secret).to_base64(),
            }))
        }
        "pk_decrypt" => {
            let secret = Curve25519SecretKey::from_slice(&secret32(req, "secret_key")?);
            let decryption = PkDecryption::from_key(secret);
            let message = PkMessage::from_base64(
                req_str(req, "ciphertext")?,
                req_str(req, "mac")?,
                req_str(req, "ephemeral")?,
            )
            .map_err(|_| "invalid backup session data".to_string())?;
            let plaintext = decryption
                .decrypt(&message)
                .map_err(|e| format!("backup decrypt failed: {e}"))?;
            Ok(json!({ "plaintext": b64e(&plaintext) }))
        }
        "pk_encrypt" => {
            let public = Curve25519PublicKey::from_base64(req_str(req, "public_key")?)
                .map_err(|_| "invalid public_key".to_string())?;
            let plaintext = b64d(req_str(req, "plaintext")?)?;
            let message = PkEncryption::from_key(public)
                .encrypt(&plaintext)
                .map_err(|e| format!("backup encrypt failed: {e}"))?;
            Ok(json!({
                "ciphertext": b64e(&message.ciphertext),
                "mac": b64e(&message.mac),
                "ephemeral": message.ephemeral_key.to_base64(),
            }))
        }
        "ed25519_public" => {
            let secret = Ed25519SecretKey::from_slice(&secret32(req, "seed")?);
            Ok(json!({ "public_key": secret.public_key().to_base64() }))
        }
        "ed25519_sign" => {
            let secret = Ed25519SecretKey::from_slice(&secret32(req, "seed")?);
            let message = b64d(req_str(req, "message")?)?;
            Ok(json!({ "signature": secret.sign(&message).to_base64() }))
        }
        "ed25519_verify" => {
            let public = Ed25519PublicKey::from_base64(req_str(req, "public_key")?)
                .map_err(|_| "invalid public_key".to_string())?;
            let signature = Ed25519Signature::from_base64(req_str(req, "signature")?)
                .map_err(|_| "invalid signature".to_string())?;
            let message = b64d(req_str(req, "message")?)?;
            Ok(json!({ "valid": public.verify(&message, &signature).is_ok() }))
        }
        "sas_new" => {
            let sas = Sas::new();
            let public_key = sas.public_key().to_base64();
            let mut seq = SAS_SEQ.lock().unwrap_or_else(|e| e.into_inner());
            *seq += 1;
            let id = format!("sas-{}", *seq);
            sas_map()
                .as_mut()
                .expect("map initialized")
                .insert(id.clone(), SasState::Pending(sas));
            Ok(json!({ "id": id, "public_key": public_key }))
        }
        "sas_establish" => {
            let id = req_str(req, "id")?.to_string();
            let their = Curve25519PublicKey::from_base64(req_str(req, "their_public_key")?)
                .map_err(|_| "invalid their_public_key".to_string())?;
            let mut guard = sas_map();
            let map = guard.as_mut().expect("map initialized");
            match map.remove(&id) {
                Some(SasState::Pending(sas)) => {
                    let established = sas
                        .diffie_hellman(their)
                        .map_err(|_| "sas key agreement failed".to_string())?;
                    map.insert(id, SasState::Established(established));
                    Ok(json!({ "ok": true }))
                }
                Some(other) => {
                    map.insert(id, other);
                    Err("sas already established".to_string())
                }
                None => Err("unknown sas id".to_string()),
            }
        }
        "sas_bytes" => {
            let id = req_str(req, "id")?;
            let info = req_str(req, "info")?;
            let guard = sas_map();
            match guard.as_ref().and_then(|m| m.get(id)) {
                Some(SasState::Established(established)) => {
                    let bytes = established.bytes(info);
                    let (a, b, c) = bytes.decimals();
                    Ok(json!({
                        "emoji_indices": bytes.emoji_indices(),
                        "decimals": [a, b, c],
                    }))
                }
                _ => Err("sas not established".to_string()),
            }
        }
        "sas_mac" => {
            let id = req_str(req, "id")?;
            let guard = sas_map();
            match guard.as_ref().and_then(|m| m.get(id)) {
                Some(SasState::Established(established)) => Ok(json!({
                    "mac": established
                        .calculate_mac(req_str(req, "input")?, req_str(req, "info")?)
                        .to_base64(),
                })),
                _ => Err("sas not established".to_string()),
            }
        }
        "sas_verify_mac" => {
            let id = req_str(req, "id")?;
            let mac = Mac::from_base64(req_str(req, "mac")?)
                .map_err(|_| "invalid mac".to_string())?;
            let guard = sas_map();
            match guard.as_ref().and_then(|m| m.get(id)) {
                Some(SasState::Established(established)) => Ok(json!({
                    "valid": established
                        .verify_mac(req_str(req, "input")?, req_str(req, "info")?, &mac)
                        .is_ok(),
                })),
                _ => Err("sas not established".to_string()),
            }
        }
        "sas_drop" => {
            let id = req_str(req, "id")?;
            if let Some(map) = sas_map().as_mut() {
                map.remove(id);
            }
            Ok(json!({ "ok": true }))
        }
        _ => Err(format!("unknown op: {op}")),
    }
}

pub fn call_json(request: &str) -> String {
    let parsed: Result<Value, _> = serde_json::from_str(request);
    let response = match parsed {
        Ok(value) => match std::panic::catch_unwind(|| call(&value)) {
            Ok(Ok(result)) => json!({ "ok": true, "result": result }),
            Ok(Err(error)) => json!({ "ok": false, "error": error }),
            Err(_) => json!({ "ok": false, "error": "crypto internal error" }),
        },
        Err(_) => json!({ "ok": false, "error": "invalid request json" }),
    };
    response.to_string()
}

/// # Safety
/// `request` must be a valid NUL-terminated UTF-8 string. The returned
/// pointer must be freed with `elephano_crypto_free`.
#[no_mangle]
pub unsafe extern "C" fn elephano_crypto_call(request: *const c_char) -> *mut c_char {
    if request.is_null() {
        return CString::new(r#"{"ok":false,"error":"null request"}"#)
            .expect("static json")
            .into_raw();
    }
    let request = unsafe { CStr::from_ptr(request) }.to_string_lossy();
    CString::new(call_json(&request))
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"encode"}"#).expect("static"))
        .into_raw()
}

/// # Safety
/// `ptr` must come from `elephano_crypto_call` and be freed once.
#[no_mangle]
pub unsafe extern "C" fn elephano_crypto_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(value: Value) -> Value {
        let response: Value = serde_json::from_str(&call_json(&value.to_string())).unwrap();
        assert_eq!(response["ok"], true, "call failed: {response}");
        response["result"].clone()
    }

    fn key() -> String {
        b64e(&[7u8; 32])
    }

    #[test]
    fn olm_round_trip() {
        let alice = call(json!({"op":"account_new","pickle_key":key()}));
        let mut bob = call(json!({"op":"account_new","pickle_key":key()}));
        bob = call(json!({
            "op":"account_generate_keys","pickle_key":key(),
            "account_pickle":bob["account_pickle"],"one_time_count":1,"fallback":true,
        }));
        let otk = bob["one_time_keys"].as_object().unwrap().values().next().unwrap().clone();
        let bob_published = call(json!({
            "op":"account_mark_published","pickle_key":key(),
            "account_pickle":bob["account_pickle"],
        }));
        let sent = call(json!({
            "op":"olm_encrypt","pickle_key":key(),
            "account_pickle":alice["account_pickle"],
            "recipient_key":bob["curve25519"],"one_time_key":otk,
            "plaintext":b64e(b"hello bob"),
        }));
        assert_eq!(sent["message_type"], 0);
        let received = call(json!({
            "op":"olm_decrypt","pickle_key":key(),
            "account_pickle":bob_published["account_pickle"],
            "sender_key":alice["curve25519"],
            "message_type":sent["message_type"],"ciphertext":sent["ciphertext"],
            "sessions":[],
        }));
        assert_eq!(b64d(received["plaintext"].as_str().unwrap()).unwrap(), b"hello bob");
        // Reply on the established session, decrypt with stored pickle.
        let reply = call(json!({
            "op":"olm_encrypt","pickle_key":key(),
            "account_pickle":bob_published["account_pickle"],
            "session_pickle":received["session_pickle"],
            "plaintext":b64e(b"hi alice"),
        }));
        let got = call(json!({
            "op":"olm_decrypt","pickle_key":key(),
            "account_pickle":alice["account_pickle"],
            "sender_key":bob["curve25519"],
            "message_type":reply["message_type"],"ciphertext":reply["ciphertext"],
            "sessions":[sent["session_pickle"]],
        }));
        assert_eq!(b64d(got["plaintext"].as_str().unwrap()).unwrap(), b"hi alice");
    }

    #[test]
    fn megolm_round_trip_and_export() {
        let created = call(json!({"op":"megolm_create","pickle_key":key()}));
        let imported = call(json!({
            "op":"megolm_import","pickle_key":key(),
            "session_key":created["session_key"],"exported":false,
        }));
        assert_eq!(imported["session_id"], created["session_id"]);
        let encrypted = call(json!({
            "op":"megolm_encrypt","pickle_key":key(),
            "pickle":created["pickle"],"plaintext":b64e(b"group secret"),
        }));
        let decrypted = call(json!({
            "op":"megolm_decrypt","pickle_key":key(),
            "pickle":imported["pickle"],"ciphertext":encrypted["ciphertext"],
        }));
        assert_eq!(b64d(decrypted["plaintext"].as_str().unwrap()).unwrap(), b"group secret");
        let exported = call(json!({
            "op":"megolm_export","pickle_key":key(),"pickle":imported["pickle"],
        }));
        let reimported = call(json!({
            "op":"megolm_import","pickle_key":key(),
            "session_key":exported["exported_key"],"exported":true,
        }));
        let again = call(json!({
            "op":"megolm_decrypt","pickle_key":key(),
            "pickle":reimported["pickle"],"ciphertext":encrypted["ciphertext"],
        }));
        assert_eq!(b64d(again["plaintext"].as_str().unwrap()).unwrap(), b"group secret");
    }

    #[test]
    fn pk_and_sas_round_trip() {
        let pk = call(json!({"op":"pk_new"}));
        let encrypted = call(json!({
            "op":"pk_encrypt","public_key":pk["public_key"],
            "plaintext":b64e(b"backup payload"),
        }));
        let decrypted = call(json!({
            "op":"pk_decrypt","secret_key":pk["secret_key"],
            "ciphertext":encrypted["ciphertext"],"mac":encrypted["mac"],
            "ephemeral":encrypted["ephemeral"],
        }));
        assert_eq!(b64d(decrypted["plaintext"].as_str().unwrap()).unwrap(), b"backup payload");

        let a = call(json!({"op":"sas_new"}));
        let b = call(json!({"op":"sas_new"}));
        call(json!({"op":"sas_establish","id":a["id"],"their_public_key":b["public_key"]}));
        call(json!({"op":"sas_establish","id":b["id"],"their_public_key":a["public_key"]}));
        let bytes_a = call(json!({"op":"sas_bytes","id":a["id"],"info":"info"}));
        let bytes_b = call(json!({"op":"sas_bytes","id":b["id"],"info":"info"}));
        assert_eq!(bytes_a, bytes_b);
        let mac = call(json!({"op":"sas_mac","id":a["id"],"input":"key","info":"mac-info"}));
        let valid = call(json!({
            "op":"sas_verify_mac","id":b["id"],"input":"key","info":"mac-info",
            "mac":mac["mac"],
        }));
        assert_eq!(valid["valid"], true);
    }

    #[test]
    fn sign_and_verify() {
        let account = call(json!({"op":"account_new","pickle_key":key()}));
        let signed = call(json!({
            "op":"account_sign","pickle_key":key(),
            "account_pickle":account["account_pickle"],
            "message":b64e(b"canonical"),
        }));
        let valid = call(json!({
            "op":"ed25519_verify","public_key":account["ed25519"],
            "message":b64e(b"canonical"),"signature":signed["signature"],
        }));
        assert_eq!(valid["valid"], true);
    }
}
