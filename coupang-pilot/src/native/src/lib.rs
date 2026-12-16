mod ax;

use napi_derive::napi;

#[napi]
pub fn read_accessibility_tree(pid: i32) -> napi::Result<String> {
    let elements = ax::read_tree(pid);
    serde_json::to_string(&elements)
        .map_err(|e| napi::Error::from_reason(e.to_string()))
}
