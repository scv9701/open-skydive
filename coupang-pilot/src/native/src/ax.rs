use serde::Serialize;
use std::ffi::c_void;
use std::ptr;

#[derive(Debug, Clone, Serialize)]
pub struct Element {
    pub id: String,
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<[f64; 4]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

const MAX_ELEMENTS: usize = 500;

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use core_foundation::base::{CFRelease, CFTypeRef, TCFType};
    use core_foundation::boolean::CFBoolean;
    use core_foundation::string::{CFString, CFStringRef};
    type AXUIElementRef = *mut c_void;
    type AXError = i32;
    const K_AX_ERROR_SUCCESS: AXError = 0;

    extern "C" {
        fn AXUIElementCreateApplication(pid: i32) -> AXUIElementRef;
        fn AXUIElementCopyAttributeValue(
            element: AXUIElementRef,
            attribute: CFStringRef,
            value: *mut CFTypeRef,
        ) -> AXError;
    }

    fn ax_get_string(element: AXUIElementRef, attr: &str) -> Option<String> {
        let key = CFString::new(attr);
        let mut value: CFTypeRef = ptr::null_mut();
        let err = unsafe { AXUIElementCopyAttributeValue(element, key.as_concrete_TypeRef(), &mut value) };
        if err != K_AX_ERROR_SUCCESS || value.is_null() {
            return None;
        }
        let cf = unsafe { CFString::wrap_under_create_rule(value as CFStringRef) };
        Some(cf.to_string())
    }

    fn ax_get_bool(element: AXUIElementRef, attr: &str) -> Option<bool> {
        let key = CFString::new(attr);
        let mut value: CFTypeRef = ptr::null_mut();
        let err = unsafe { AXUIElementCopyAttributeValue(element, key.as_concrete_TypeRef(), &mut value) };
        if err != K_AX_ERROR_SUCCESS || value.is_null() {
            return None;
        }
        let cf = unsafe { CFBoolean::wrap_under_create_rule(value as _) };
        Some(cf == CFBoolean::true_value())
    }

    extern "C" {
        fn CFArrayGetCount(arr: CFTypeRef) -> isize;
        fn CFArrayGetValueAtIndex(arr: CFTypeRef, idx: isize) -> *const c_void;
        fn CFRetain(cf: CFTypeRef) -> CFTypeRef;
    }

    fn ax_get_children(element: AXUIElementRef) -> Vec<AXUIElementRef> {
        let key = CFString::new("AXChildren");
        let mut value: CFTypeRef = ptr::null_mut();
        let err = unsafe { AXUIElementCopyAttributeValue(element, key.as_concrete_TypeRef(), &mut value) };
        if err != K_AX_ERROR_SUCCESS || value.is_null() {
            return Vec::new();
        }
        let count = unsafe { CFArrayGetCount(value) };
        let mut result = Vec::new();
        for i in 0..count {
            let child = unsafe { CFArrayGetValueAtIndex(value, i) } as AXUIElementRef;
            if !child.is_null() {
                unsafe { CFRetain(child as CFTypeRef) };
                result.push(child);
            }
        }
        unsafe { CFRelease(value) };
        result
    }

    fn ax_get_frame(element: AXUIElementRef) -> Option<[f64; 4]> {
        let pos_key = CFString::new("AXPosition");
        let size_key = CFString::new("AXSize");
        let mut pos_ref: CFTypeRef = ptr::null_mut();
        let mut size_ref: CFTypeRef = ptr::null_mut();

        let err1 = unsafe { AXUIElementCopyAttributeValue(element, pos_key.as_concrete_TypeRef(), &mut pos_ref) };
        let err2 = unsafe { AXUIElementCopyAttributeValue(element, size_key.as_concrete_TypeRef(), &mut size_ref) };

        if err1 != K_AX_ERROR_SUCCESS || err2 != K_AX_ERROR_SUCCESS || pos_ref.is_null() || size_ref.is_null() {
            if !pos_ref.is_null() { unsafe { CFRelease(pos_ref) }; }
            if !size_ref.is_null() { unsafe { CFRelease(size_ref) }; }
            return None;
        }

        #[repr(C)]
        struct CGPoint { x: f64, y: f64 }
        #[repr(C)]
        struct CGSize { w: f64, h: f64 }

        extern "C" {
            fn AXValueGetValue(value: CFTypeRef, r#type: u32, out: *mut c_void) -> bool;
        }

        let mut point = CGPoint { x: 0.0, y: 0.0 };
        let mut size = CGSize { w: 0.0, h: 0.0 };

        let got_pos = unsafe { AXValueGetValue(pos_ref, 1, &mut point as *mut _ as *mut c_void) };
        let got_size = unsafe { AXValueGetValue(size_ref, 2, &mut size as *mut _ as *mut c_void) };

        unsafe { CFRelease(pos_ref) };
        unsafe { CFRelease(size_ref) };

        if got_pos && got_size {
            Some([point.x, point.y, size.w, size.h])
        } else {
            None
        }
    }

    pub fn read_tree(pid: i32) -> Vec<Element> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return Vec::new();
        }

        let mut elements = Vec::new();
        // app is the root; children pushed later are CFRetained by ax_get_children
        let mut stack: Vec<(AXUIElementRef, bool)> = vec![(app, false)];

        while let Some((el, retained)) = stack.pop() {
            if elements.len() >= MAX_ELEMENTS {
                if retained { unsafe { CFRelease(el as CFTypeRef) }; }
                break;
            }

            let role = ax_get_string(el, "AXRole").unwrap_or_default();
            if role.is_empty() {
                if retained { unsafe { CFRelease(el as CFTypeRef) }; }
                continue;
            }

            let label = ax_get_string(el, "AXTitle")
                .or_else(|| ax_get_string(el, "AXDescription"))
                .or_else(|| ax_get_string(el, "AXLabel"));
            let value = ax_get_string(el, "AXValue");
            let enabled = ax_get_bool(el, "AXEnabled");
            let frame = ax_get_frame(el);

            let id = format!("e{}", elements.len());
            elements.push(Element { id, role, label, value, frame, enabled });

            let children = ax_get_children(el);
            for child in children.into_iter().rev() {
                stack.push((child, true));
            }

            if retained { unsafe { CFRelease(el as CFTypeRef) }; }
        }

        // release any remaining retained elements on the stack
        for (el, retained) in stack {
            if retained { unsafe { CFRelease(el as CFTypeRef) }; }
        }

        unsafe { CFRelease(app as CFTypeRef) };
        elements
    }
}

#[cfg(not(target_os = "macos"))]
mod macos {
    use super::*;

    pub fn read_tree(_pid: i32) -> Vec<Element> {
        Vec::new()
    }
}

pub fn read_tree(pid: i32) -> Vec<Element> {
    macos::read_tree(pid)
}
