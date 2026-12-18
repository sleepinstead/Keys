fn main() {
    // The UI is embedded from ../../web/dist: build it first (npm run build does).
    println!("cargo:rerun-if-changed=../../web/dist");
    tauri_build::build()
}
