mod ax;
mod input;

use napi_derive::napi;

#[napi]
pub fn read_accessibility_tree(pid: i32) -> napi::Result<String> {
    let elements = ax::read_tree(pid);
    serde_json::to_string(&elements)
        .map_err(|e| napi::Error::from_reason(e.to_string()))
}

#[napi]
pub fn native_mouse_move(x: f64, y: f64) {
    input::mouse_move(x, y);
}

#[napi]
pub fn native_mouse_click(x: f64, y: f64) {
    input::mouse_click(x, y);
}

#[napi]
pub fn native_key_type(text: String) {
    input::key_type(&text);
}

#[napi]
pub fn native_key_press(keys: String) {
    input::key_press(&keys);
}

#[napi]
pub fn native_scroll(x: f64, y: f64, dy: i32) {
    input::scroll(x, y, dy);
}
