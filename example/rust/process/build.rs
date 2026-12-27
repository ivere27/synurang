use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let root = manifest_dir.join("../../..");
    let example_api = root.join("example/api");
    let core_api = root.join("api");
    let example_proto = example_api.join("example.proto");
    let core_proto = core_api.join("core.proto");
    let cache_proto = core_api.join("cache.proto");

    println!("cargo:rerun-if-changed={}", example_proto.display());
    println!("cargo:rerun-if-changed={}", core_proto.display());
    println!("cargo:rerun-if-changed={}", cache_proto.display());

    prost_build::Config::new()
        .compile_protos(
            &[&example_proto, &core_proto, &cache_proto],
            &[&example_api, &core_api],
        )
        .expect("prost compile example protos");
}
