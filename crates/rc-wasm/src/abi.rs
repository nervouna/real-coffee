#![allow(unsafe_code)]

use crate::dispatch::{dispatch_json, error_json};
use std::alloc::{Layout, alloc, dealloc};
use std::ptr::{
    copy_nonoverlapping, with_exposed_provenance, with_exposed_provenance_mut, write_bytes,
};
use std::slice;
use zeroize::Zeroize;

const MAX_RANDOM_CHUNK: usize = 65_536;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn rc_wasm_get_random(ptr: *mut u8, len: usize) -> i32;
}

#[unsafe(no_mangle)]
unsafe extern "Rust" fn __getrandom_v03_custom(
    dest: *mut u8,
    len: usize,
) -> Result<(), getrandom::Error> {
    if len == 0 {
        return Ok(());
    }
    if dest.is_null() {
        return Err(getrandom::Error::UNEXPECTED);
    }
    unsafe {
        write_bytes(dest, 0, len);
    }
    let mut offset = 0_usize;
    while offset < len {
        let chunk = (len - offset).min(MAX_RANDOM_CHUNK);
        let status = unsafe { rc_wasm_get_random(dest.add(offset), chunk) };
        if status != 0 {
            return Err(getrandom::Error::UNEXPECTED);
        }
        offset += chunk;
    }
    Ok(())
}

fn alloc_raw(len: u32) -> u32 {
    let Ok(size) = usize::try_from(len) else {
        return 0;
    };
    if size == 0 {
        return 0;
    }
    let Ok(layout) = Layout::from_size_align(size, 1) else {
        return 0;
    };
    let ptr = unsafe { alloc(layout) };
    if ptr.is_null() {
        return 0;
    }
    if let Ok(addr) = u32::try_from(ptr.expose_provenance()) {
        addr
    } else {
        unsafe {
            dealloc(ptr, layout);
        }
        0
    }
}

fn dealloc_raw(ptr: u32, len: u32) {
    let Ok(size) = usize::try_from(len) else {
        return;
    };
    if ptr == 0 || size == 0 {
        return;
    }
    let Ok(layout) = Layout::from_size_align(size, 1) else {
        return;
    };
    let Ok(addr) = usize::try_from(ptr) else {
        return;
    };
    let raw_ptr = with_exposed_provenance_mut::<u8>(addr);
    unsafe {
        write_bytes(raw_ptr, 0, size);
        dealloc(raw_ptr, layout);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rc_wasm_alloc(len: u32) -> u32 {
    alloc_raw(len)
}

#[unsafe(no_mangle)]
pub extern "C" fn rc_wasm_dealloc(ptr: u32, len: u32) {
    dealloc_raw(ptr, len);
}

#[unsafe(no_mangle)]
pub extern "C" fn rc_wasm_free_result(packed: u64) {
    let out_ptr = u32::try_from(packed >> 32).unwrap_or(0);
    let out_len = u32::try_from(packed & u64::from(u32::MAX)).unwrap_or(0);
    dealloc_raw(out_ptr, out_len);
}

#[unsafe(no_mangle)]
pub extern "C" fn rc_wasm_invoke(ptr: u32, len: u32) -> u64 {
    let mut response = if len == 0 {
        dispatch_json("")
    } else if ptr == 0 {
        error_json("invalid_input", "null request pointer")
    } else if let (Ok(size), Ok(addr)) = (usize::try_from(len), usize::try_from(ptr)) {
        let raw_ptr = with_exposed_provenance::<u8>(addr);
        let bytes = unsafe { slice::from_raw_parts(raw_ptr, size) };
        match std::str::from_utf8(bytes) {
            Ok(req) => dispatch_json(req),
            Err(_) => error_json("invalid_input", "request payload is not valid UTF-8"),
        }
    } else {
        error_json("invalid_input", "request length out of range")
    };

    let Ok(out_len) = u32::try_from(response.len()) else {
        response.zeroize();
        return 0;
    };
    if out_len == 0 {
        response.zeroize();
        return 0;
    }
    let out_ptr = alloc_raw(out_len);
    if out_ptr == 0 {
        response.zeroize();
        return 0;
    }
    let Ok(out_addr) = usize::try_from(out_ptr) else {
        dealloc_raw(out_ptr, out_len);
        response.zeroize();
        return 0;
    };
    let dst = with_exposed_provenance_mut::<u8>(out_addr);
    unsafe {
        copy_nonoverlapping(response.as_ptr(), dst, response.len());
    }
    response.zeroize();
    (u64::from(out_ptr) << 32) | u64::from(out_len)
}
