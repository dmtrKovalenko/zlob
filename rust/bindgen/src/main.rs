//! Writes `rust/src/ffi.rs` from `include/zlob.h`. With `--check`, fails
//! instead when the committed file is out of date.
//!
//! The bindings are committed so that building zlob needs no libclang. They
//! hold no type whose width depends on the target: `size_t` becomes `usize`,
//! the fixed-width integers become `i32`/`u64`/..., and layout tests (which
//! would pin 64-bit sizes) are left out. The generator runs once per target
//! in `TARGETS` and fails when any of them gives different text.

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

// The targets the header is checked against: 32-bit and 64-bit, both byte
// orders, and the Linux, macOS and Windows ABIs. The first one is the reference.
const TARGETS: &[&str] = &[
    "x86_64-unknown-linux-gnu",
    "i686-unknown-linux-gnu",
    "armv7-unknown-linux-gnueabihf",
    "aarch64-unknown-linux-gnu",
    "powerpc64le-unknown-linux-gnu",
    "s390x-unknown-linux-gnu",
    "riscv64-unknown-linux-gnu",
    "x86_64-apple-darwin",
    "aarch64-apple-darwin",
    "x86_64-pc-windows-gnu",
    "x86_64-pc-windows-msvc",
    "i686-pc-windows-msvc",
    "aarch64-pc-windows-msvc",
];

fn main() {
    let check = std::env::args().any(|a| a == "--check");
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let header = root.join("include/zlob.h");
    let out = root.join("rust/src/ffi.rs");

    let stubs = std::env::temp_dir().join(format!("zlob-bindgen-{}", std::process::id()));
    std::fs::create_dir_all(&stubs).unwrap();
    std::fs::write(stubs.join("stddef.h"), STDDEF_STUB).unwrap();
    std::fs::write(stubs.join("stdint.h"), STDINT_STUB).unwrap();

    let generate = |target: &str| {
        bindgen::Builder::default()
            .header(header.to_str().unwrap())
            .clang_arg("-nostdinc")
            .clang_arg(format!("-I{}", stubs.display()))
            .clang_arg(format!("--target={target}"))
            .use_core()
            .generate_comments(false)
            .layout_tests(false)
            .default_macro_constant_type(bindgen::MacroTypeVariation::Signed)
            .generate()
            .unwrap_or_else(|e| {
                panic!("bindgen failed on {} for {target}: {e:?}", header.display())
            })
            .to_string()
    };

    // One ffi.rs serves every target, so every target must give the same text.
    let bindings = generate(TARGETS[0]);
    let mut differing = Vec::new();
    for target in &TARGETS[1..] {
        if generate(target) != bindings {
            differing.push(*target);
        }
    }
    let _ = std::fs::remove_dir_all(&stubs);

    assert!(
        differing.is_empty(),
        "zlob.h gives different bindings for {differing:?} than for {}; \
         use only types whose Rust spelling is the same on every target",
        TARGETS[0]
    );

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
