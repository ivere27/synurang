use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let root = manifest_dir.join("../../..");
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let proto_dir = root.join("test/call");
    let proto = proto_dir.join("conformance.proto");

    println!("cargo:rerun-if-changed={}", proto.display());
    println!("cargo:rerun-if-env-changed=SYNURANG_GENERATOR");

    prost_build::Config::new()
        .out_dir(&out_dir)
        .compile_protos(&[&proto], &[&proto_dir])
        .expect("prost compile conformance.proto");

    let generator = std::env::var("SYNURANG_GENERATOR").unwrap_or_else(|_| {
        root.join(format!(
            "target/debug/protoc-gen-synurang-ffi{}",
            std::env::consts::EXE_SUFFIX
        ))
        .display()
        .to_string()
    });
    println!("cargo:rerun-if-changed={generator}");
    for mode in ["module", "client"] {
        let status = Command::new("protoc")
            .arg("-I")
            .arg(&proto_dir)
            .arg(format!("--plugin=protoc-gen-synurang-ffi={generator}"))
            .arg(format!(
                "--synurang-ffi_out=lang=rust,mode={mode}:{}",
                out_dir.display()
            ))
            .arg(&proto)
            .status()
            .expect("run protoc");
        assert!(status.success(), "protoc mode={mode} failed");
    }
}
