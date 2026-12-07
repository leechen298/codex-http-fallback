# Codex HTTP fallback for macOS

This community patch gives an existing Codex request a chance to recover over HTTP when its replacement WebSocket connects but sends no response. It uses the existing HTTP fallback and targets the Codex backend bundled with ChatGPT for macOS.

With the built-in OpenAI provider, the fallback uses SSE over HTTPS to the configured OpenAI endpoint. TLS certificate verification stays enabled. The loopback tests use an isolated local endpoint and synthetic credentials.

The patch applies a 30-second first-response deadline to a sampling retry on a replacement WebSocket after a transport interruption. A normal first request and a recovered request that receives a provider response keep the upstream behavior. The client closes the affected WebSocket before falling back.

## Build and test

The patch targets upstream Codex `rust-v0.174.0-alpha.17` at commit `097a2c3a077df104c771fd85e4707ed8030b0579`. Build with the macOS Command Line Tools and Rust 1.99.1 installed through rustup.

```sh
rustup toolchain install 1.99.1 --profile minimal
./scripts/build.sh
python3 tests/verify_transport.py "$PWD/build/target/release/codex"
```

The transport test uses loopback servers and synthetic credentials. It checks the fallback and verifies that normal WebSocket requests can continue.

Tested on Apple Silicon with macOS 26.7.3 and ChatGPT desktop 26.1201.41126. In the loopback test, the patched client switched to HTTP 30 seconds after reconnecting to an unresponsive WebSocket. The two control requests completed over WebSocket after 31 seconds. On the same Mac, a normal Dock launch started the patched backend and model requests returned successfully.

If the repository is in an iCloud-synced folder, set `CODEX_HTTP_FALLBACK_BUILD_DIR` to an absolute path on local storage. The script prints the path to the finished binary.

## Use with ChatGPT

```sh
./scripts/macos.sh install "$PWD/build/target/release/codex"
./scripts/macos.sh status
```

After active Codex work finishes, quit ChatGPT and reopen it from the Dock or Spotlight. The per-user LaunchAgent makes the backend override available at login. Your original ChatGPT app launches the patched backend and uses its own bundled helper resources. The launcher selects the stock Codex backend if a desktop update changes the bundled Codex version.

To restore the stock backend, run `./scripts/macos.sh uninstall`, then quit and reopen ChatGPT when convenient.

## License

The [Apache License 2.0](LICENSE) covers this patch. The bundled upstream notice is in [NOTICE](NOTICE). The upstream source is [OpenAI Codex](https://github.com/openai/codex/tree/rust-v0.174.0-alpha.17).
