# Releasing

A release is a tag on `main` plus a GitHub release. It carries the
checksums file and three bills of materials, all CycloneDX 1.6 JSON:

| File | Lists |
|---|---|
| `claude-flight-VERSION.sbom.cdx.json` | the software components in the release (the scripts and their files) |
| `claude-flight-VERSION.cbom.cdx.json` | the cryptography the project itself implements or configures: none |
| `claude-flight-VERSION.aibom.cdx.json` | the models and AI services the project itself calls at runtime: none |

The CBOM and AIBOM are generated from inventories (`docs/crypto.toml`,
`docs/ai.toml`). The project has neither, so no inventory file exists and both
BOMs state that they are empty (`inventory:crypto:none`, `inventory:ai:none`).
An absent file and an empty product must not look the same. If a change adds
cryptography or an AI call, `python tools/bom.py check` fails until the
inventory file is written; CI and `ci/check-scaffolding.sh` run it.

Notes on what "none" means: `flight-doctor` drives a `claude` session in tmux
and may post a notification with `curl`; TLS there is `curl`'s, and the AI is
the Claude Code session being watched, not a service this code calls.

## Steps

The release is made by hand from a clean checkout of the tagged commit. The
SBOM generator is pinned; run it where no write token is available, and attach
the files afterwards.

```sh
VERSION=0.3.0                       # the tag without the leading v
export SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)   # same tag, same bytes
mkdir -p dist

# 1. SBOM (pinned generator; Go toolchain or a downloaded, checksum-verified binary)
go run github.com/anchore/syft/cmd/syft@v1.58.0 dir:. -q \
  -o cyclonedx-json@1.6=dist/claude-flight-$VERSION.sbom.cdx.json \
  --source-name claude-flight --source-version "$VERSION"

# 2. CBOM and AIBOM from the inventories
python3 tools/bom.py cbom  --name claude-flight --version "$VERSION" --out dist/claude-flight-$VERSION.cbom.cdx.json
python3 tools/bom.py aibom --name claude-flight --version "$VERSION" --out dist/claude-flight-$VERSION.aibom.cdx.json

# 3. all three present, CycloneDX 1.6, same product and version
python3 tools/bom.py verify dist

# 4. checksums over every release file, then attach everything
( cd dist && sha256sum ./*.cdx.json > SHA256SUMS )
gh release create "v$VERSION" dist/* --title "v$VERSION" --notes-file NOTES.md
```

If the release also ships a source archive, add it to `SHA256SUMS` before the
last step. Do not edit a BOM by hand; fix the inventory or the tool.
