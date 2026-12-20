{lib, rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "clickhouse-ingestor-rs";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ./ingestor-rs;
    filter = path: _type:
    (path == toString ./ingestor-rs)
    || (path == toString ./ingestor-rs/src)
    || (path == toString ./ingestor-rs/config)
    || (lib.hasSuffix ".rs" path)
    || (lib.hasSuffix ".lock" path)
    || (lib.hasSuffix ".toml" path);
  };

  cargoLock.lockFile = ./ingestor-rs/Cargo.lock;

  meta.mainProgram = "clickhouse-ingestor";
}

