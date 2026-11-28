//! Writes `rust/src/ffi.rs` from `include/zlob.h`. With `--check`, fails
//! instead when the committed file is out of date.
//!
//! The bindings are committed so that building zlob needs no libclang. They
//! hold no type whose width depends on the target: `size_t` becomes `usize`,
//! the fixed-width integers become `i32`/`u64`/..., and layout tests (which
//! would pin 64-bit sizes) are left out.

use std::path::Path;

// Self-contained stand-ins for the two system headers zlob.h includes, so
// generation does not depend on the host's libc headers.
const STDDEF_STUB: &str = "#pragma once\ntypedef __SIZE_TYPE__ size_t;\n";
const STDINT_STUB: &str = "#pragma once\n\
typedef __INT8_TYPE__ int8_t;\n\
typedef __INT16_TYPE__ int16_t;\n\
typedef __INT32_TYPE__ int32_t;\n\
typedef __INT64_TYPE__ int64_t;\n\
typedef __UINT8_TYPE__ uint8_t;\n\
typedef __UINT16_TYPE__ uint16_t;\n\
typedef __UINT32_TYPE__ uint32_t;\n\
typedef __UINT64_TYPE__ uint64_t;\n\
typedef __INTPTR_TYPE__ intptr_t;\n\
typedef __UINTPTR_TYPE__ uintptr_t;\n";

const PREAMBLE: &str = "// Generated from include/zlob.h by rust/bindgen. Do not edit:\n\
// run `make rust-bindings` after changing the header.\n\n";

fn main() {
    let check = std::env::args().any(|a| a == "--check");
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let header = root.join("include/zlob.h");
    let out = root.join("rust/src/ffi.rs");

    let stubs = std::env::temp_dir().join(format!("zlob-bindgen-{}", std::process::id()));
    std::fs::create_dir_all(&stubs).unwrap();
    std::fs::write(stubs.join("stddef.h"), STDDEF_STUB).unwrap();
    std::fs::write(stubs.join("stdint.h"), STDINT_STUB).unwrap();

    let bindings = bindgen::Builder::default()
        .header(header.to_str().unwrap())
        .clang_arg("-nostdinc")
        .clang_arg(format!("-I{}", stubs.display()))
        .use_core()
        .generate_comments(false)
        .layout_tests(false)
        .default_macro_constant_type(bindgen::MacroTypeVariation::Signed)
        .generate()
        .unwrap_or_else(|e| panic!("bindgen failed on {}: {e:?}", header.display()));
    let _ = std::fs::remove_dir_all(&stubs);

    let text = format!("{PREAMBLE}{bindings}");
    for forbidden in ["c_long", "c_ulong", "c_longlong", "c_ulonglong"] {
        assert!(
            !text.contains(&format!("::{forbidden}")),
            "zlob.h uses a C type of target-dependent width ({forbidden}); \
             use a fixed-width type so one ffi.rs fits every target"
        );
    }

    if check {
        let committed = std::fs::read_to_string(&out).unwrap_or_default();
        if committed != text {
            eprintln!("{} is out of date: run `make rust-bindings`", out.display());
            std::process::exit(1);
        }
        println!("{} is up to date", out.display());
    } else {
        std::fs::write(&out, text).unwrap();
        println!("wrote {}", out.display());
    }
}
