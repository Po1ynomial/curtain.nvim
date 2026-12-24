test:
    cargo build --manifest-path service/Cargo.toml --release --locked
    cargo test --manifest-path service/Cargo.toml --release --locked
    for test in tests/*.lua; do CURTAIN_SERVICE="$PWD/service/target/release/curtain-service" nvim --headless --clean -l "$test" || exit 1; done

fmt:
    cargo fmt --manifest-path service/Cargo.toml --all
    stylua lua tests benchmarks
