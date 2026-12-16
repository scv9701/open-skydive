use std::ffi::c_void;

#[cfg(target_os = "macos")]
mod macos {
    use std::ffi::c_void;
    use std::thread;
    use std::time::Duration;

    type CGEventRef = *mut c_void;
    type CGEventSourceRef = *mut c_void;

    #[repr(u32)]
    #[allow(non_camel_case_types)]
    enum CGEventType {
        kCGEventLeftMouseDown = 1,
        kCGEventLeftMouseUp = 2,
        kCGEventMouseMoved = 5,
        kCGEventKeyDown = 10,
        kCGEventKeyUp = 11,
        kCGEventScrollWheel = 22,
    }

    #[repr(u32)]
    #[allow(non_camel_case_types, dead_code)]
    enum CGMouseButton {
        kCGMouseButtonLeft = 0,
    }

    #[repr(u32)]
    #[allow(non_camel_case_types)]
    enum CGEventTapLocation {
        kCGHIDEventTap = 0,
    }

    #[repr(C)]
    #[derive(Copy, Clone)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    extern "C" {
        fn CGEventCreateMouseEvent(
            source: CGEventSourceRef,
            event_type: CGEventType,
            mouse_cursor_position: CGPoint,
            mouse_button: CGMouseButton,
        ) -> CGEventRef;

        fn CGEventCreateKeyboardEvent(
            source: CGEventSourceRef,
            virtual_key: u16,
            key_down: bool,
        ) -> CGEventRef;

        fn CGEventCreateScrollWheelEvent2(
            source: CGEventSourceRef,
            units: u32,
            wheel_count: u32,
            wheel1: i32,
            wheel2: i32,
            wheel3: i32,
        ) -> CGEventRef;

        fn CGEventPost(tap: CGEventTapLocation, event: CGEventRef);
        fn CGEventKeyboardSetUnicodeString(event: CGEventRef, len: u32, chars: *const u16);
        fn CFRelease(cf: *mut c_void);
    }

    pub fn mouse_move(x: f64, y: f64) {
        let point = CGPoint { x, y };
        unsafe {
            let event = CGEventCreateMouseEvent(
                std::ptr::null_mut(),
                CGEventType::kCGEventMouseMoved,
                point,
                CGMouseButton::kCGMouseButtonLeft,
            );
            if !event.is_null() {
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, event);
                CFRelease(event);
            }
        }
    }

    pub fn mouse_click(x: f64, y: f64) {
        let point = CGPoint { x, y };
        unsafe {
            let down = CGEventCreateMouseEvent(
                std::ptr::null_mut(),
                CGEventType::kCGEventLeftMouseDown,
                point,
                CGMouseButton::kCGMouseButtonLeft,
            );
            let up = CGEventCreateMouseEvent(
                std::ptr::null_mut(),
                CGEventType::kCGEventLeftMouseUp,
                point,
                CGMouseButton::kCGMouseButtonLeft,
            );
            if !down.is_null() && !up.is_null() {
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, down);
                thread::sleep(Duration::from_millis(80));
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, up);
                CFRelease(down);
                CFRelease(up);
            }
        }
    }

    pub fn key_type(text: &str) {
        for ch in text.chars() {
            let mut utf16 = [0u16; 2];
            let encoded = ch.encode_utf16(&mut utf16);
            let len = encoded.len() as u32;
            unsafe {
                let down = CGEventCreateKeyboardEvent(std::ptr::null_mut(), 0, true);
                let up = CGEventCreateKeyboardEvent(std::ptr::null_mut(), 0, false);
                if !down.is_null() && !up.is_null() {
                    CGEventKeyboardSetUnicodeString(down, len, utf16.as_ptr());
                    CGEventKeyboardSetUnicodeString(up, len, utf16.as_ptr());
                    CGEventPost(CGEventTapLocation::kCGHIDEventTap, down);
                    thread::sleep(Duration::from_millis(10));
                    CGEventPost(CGEventTapLocation::kCGHIDEventTap, up);
                    CFRelease(down);
                    CFRelease(up);
                }
            }
        }
    }

    pub fn key_press(keys: &str) {
        let keycode = match keys.to_lowercase().as_str() {
            "return" | "enter" => 36u16,
            "tab" => 48,
            "space" => 49,
            "delete" | "backspace" => 51,
            "escape" | "esc" => 53,
            "left" => 123,
            "right" => 124,
            "down" => 125,
            "up" => 126,
            _ => return,
        };
        unsafe {
            let down = CGEventCreateKeyboardEvent(std::ptr::null_mut(), keycode, true);
            let up = CGEventCreateKeyboardEvent(std::ptr::null_mut(), keycode, false);
            if !down.is_null() && !up.is_null() {
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, down);
                thread::sleep(Duration::from_millis(10));
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, up);
                CFRelease(down);
                CFRelease(up);
            }
        }
    }

    pub fn scroll(_x: f64, _y: f64, dy: i32) {
        unsafe {
            let event = CGEventCreateScrollWheelEvent2(
                std::ptr::null_mut(),
                0, // kCGScrollEventUnitPixel
                1, // wheel_count
                dy * 10,
                0,
                0,
            );
            if !event.is_null() {
                CGEventPost(CGEventTapLocation::kCGHIDEventTap, event);
                CFRelease(event);
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod macos {
    pub fn mouse_move(_x: f64, _y: f64) {}
    pub fn mouse_click(_x: f64, _y: f64) {}
    pub fn key_type(_text: &str) {}
    pub fn key_press(_keys: &str) {}
    pub fn scroll(_x: f64, _y: f64, _dy: i32) {}
}

pub fn mouse_move(x: f64, y: f64) { macos::mouse_move(x, y) }
pub fn mouse_click(x: f64, y: f64) { macos::mouse_click(x, y) }
pub fn key_type(text: &str) { macos::key_type(text) }
pub fn key_press(keys: &str) { macos::key_press(keys) }
pub fn scroll(x: f64, y: f64, dy: i32) { macos::scroll(x, y, dy) }
