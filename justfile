# List the available tasks.
default:
    @just --list

# Run safe tests. No real notifications are sent.
test: test-lib test-dismiss

# Run Rust library tests.
test-lib:
    cargo -q test --lib

# Compile the polling test targets.
build-dismiss:
    cargo -q test --test dismiss_poll --no-run

# Run the regression against a fake Notification Center.
test-dismiss:
    cargo -q test --test dismiss_poll

# Build the library.
build:
    cargo -q build

# Check Rust and Objective-C formatting without changing files.
fmt-check:
    cargo -q fmt --all -- --check
    clang-format --dry-run --Werror objc/*.h objc/*.m

# Run Rust lint checks.
lint:
    cargo -q clippy --all-targets -- -D warnings

# Run safe tests, lint checks, and formatting checks.
check: test lint fmt-check

# Run the same checks as CI.
ci:
    cargo check
    cargo test --no-run
    cargo test --all-features
    cargo clippy --all-targets --all-features -- -D warnings
    cargo fmt --all -- --check
    clang-format --dry-run --Werror objc/*.h objc/*.m
