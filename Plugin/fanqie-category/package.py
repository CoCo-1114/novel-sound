"""Package the Fanqie JSON v1 guest as a signed three-file ZIP."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import zipfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--module", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--source-id")
    parser.add_argument("--name")
    parser.add_argument("--openssl", default="openssl")
    args = parser.parse_args()

    module = args.module.read_bytes()
    if not module.startswith(b"\0asm\x01\0\0\0") or len(module) > 12 * 1024 * 1024:
        parser.error("module must be a WebAssembly binary of at most 12 MiB")
    public_key = subprocess.check_output([
        args.openssl, "pkey", "-in", str(args.key), "-pubout", "-outform", "DER",
    ])
    ed25519_header = bytes.fromhex("302a300506032b6570032100")
    if not public_key.startswith(ed25519_header) or len(public_key) != len(ed25519_header) + 32:
        parser.error("the signing key must be an Ed25519 private key")

    manifest = json.loads(Path(__file__).with_name("manifest-template.json").read_text(encoding="utf-8"))
    if args.source_id:
        manifest["sourceId"] = args.source_id
    if args.name:
        manifest["name"] = args.name
    manifest["publisher"] = base64.b64encode(public_key[len(ed25519_header):]).decode("ascii")
    manifest["moduleSha256"] = hashlib.sha256(module).hexdigest()
    manifest_bytes = json.dumps(manifest, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    with tempfile.TemporaryDirectory(prefix="fanqie-manifest-") as work:
        manifest_file = Path(work) / "manifest.json"
        manifest_file.write_bytes(manifest_bytes)
        signature = subprocess.check_output([
            args.openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(args.key),
            "-in", str(manifest_file),
        ])
    if len(signature) != 64:
        parser.error("invalid Ed25519 signature length")

    with zipfile.ZipFile(args.output, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        archive.writestr("manifest.json", manifest_bytes)
        archive.writestr("manifest.sig", signature)
        archive.writestr("source.wasm", module)
    print(f"{args.output} ({args.output.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
