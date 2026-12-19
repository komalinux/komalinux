#!/usr/bin/env python3
import hashlib
import json
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import serialization


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fail(message: str) -> int:
    print(f"[FAIL] kernel-builder-artifacts: {message}")
    return 1


BUILD_ID_PATTERN = re.compile(r"^.+-koma\.(\d+)$")


def select_latest_build(output_root: Path) -> Path:
    candidates = []
    for manifest_path in output_root.glob("*/manifest.json"):
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            continue

        build_dir = manifest_path.parent
        build_id = manifest.get("build_id")
        if not isinstance(build_id, str):
            continue

        match = BUILD_ID_PATTERN.fullmatch(build_id)
        if match and build_dir.name == build_id:
            candidates.append((int(match.group(1)), build_dir))

    if not candidates:
        return None
    return max(candidates, key=lambda candidate: candidate[0])[1]


def main() -> int:
    if len(sys.argv) > 2:
        return fail("usage: test_kernel_builder.py [build-dir]")

    root = Path(__file__).resolve().parents[2]
    if len(sys.argv) == 2:
        build_dir = Path(sys.argv[1]).resolve()
    else:
        build_dir = select_latest_build(root / "build/output")
        if build_dir is None:
            return fail("no build/output/<build_id> found")
        print(f"Using build directory: {build_dir}")

    required = [
        "vmlinuz",
        "manifest.json",
        "manifest.json.sig",
        "signing_key.x509",
        "ed25519-public.pem",
        "initramfs.cpio.zst",
        "modules.tar.zst",
    ]
    missing = [name for name in required if not (build_dir / name).is_file()]
    if missing:
        return fail("missing files: " + ", ".join(missing))

    build_match = BUILD_ID_PATTERN.fullmatch(build_dir.name)
    if not build_match:
        return fail("build directory name must use the <version>-koma.<counter> format")
    kernel_version = build_dir.name.rsplit("-koma.", 1)[0]
    kernel_config = root / "build/kernel-source" / f"linux-{kernel_version}" / ".config"
    if not kernel_config.is_file():
        return fail(f"effective kernel .config is missing for Linux {kernel_version}")
    config_text = kernel_config.read_text(encoding="utf-8")
    for required_option in (
        "CONFIG_KEXEC=y",
        "CONFIG_KEXEC_FILE=y",
        "CONFIG_RD_ZSTD=y",
    ):
        if required_option not in config_text.splitlines():
            return fail(f"missing effective kernel option: {required_option}")
    if re.search(r"^CONFIG_WATCHDOG(?:_CORE)?=(?:y|m)$", config_text, re.MULTILINE):
        return fail("watchdog support must not be enabled in the effective kernel config")

    try:
        manifest = json.loads((build_dir / "manifest.json").read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError) as error:
        return fail(f"invalid manifest.json: {error}")

    build_id = manifest.get("build_id")
    if not isinstance(build_id, str) or not BUILD_ID_PATTERN.fullmatch(build_id):
        return fail("manifest build_id must use the <version>-koma.<counter> format")
    if build_dir.name != build_id:
        return fail(
            f"build directory name mismatch: directory={build_dir.name} "
            f"build_id={build_id}"
        )

    required_manifest = {
        "schema_version",
        "build_id",
        "arch",
        "created_at",
        "vmlinuz_sha256",
        "initramfs_sha256",
        "module_signing_cert_sha256",
        "module_signing_cert_file",
        "modules_archive",
    }
    missing_keys = sorted(required_manifest - manifest.keys())
    if missing_keys:
        return fail("manifest schema missing: " + ", ".join(missing_keys))
    if manifest["schema_version"] != 2:
        return fail("manifest schema_version must be 2")
    if {"capabilities", "modalias_index", "modules"} & manifest.keys():
        return fail("manifest contains legacy Schema v1 fields")
    if manifest["arch"] != "x86_64":
        return fail("manifest arch must be x86_64")
    if sha256(build_dir / "vmlinuz") != manifest["vmlinuz_sha256"]:
        return fail("vmlinuz SHA256 mismatch")
    if sha256(build_dir / "initramfs.cpio.zst") != manifest["initramfs_sha256"]:
        return fail("initramfs SHA256 mismatch")
    cert = build_dir / "signing_key.x509"
    if sha256(cert) != manifest["module_signing_cert_sha256"]:
        return fail("module signing certificate SHA256 mismatch")

    modules_archive = manifest["modules_archive"]
    if modules_archive.get("file") != "modules.tar.zst":
        return fail("modules_archive.file must be modules.tar.zst")
    if sha256(build_dir / "modules.tar.zst") != modules_archive.get("sha256"):
        return fail("modules archive SHA256 mismatch")
    source = next(
        (
            candidate
            for candidate in (root / "build/kernel-source").glob("linux-*")
            if candidate.is_dir()
        ),
        None,
    )
    extractor = source / "scripts/extract-module-sig.pl" if source else None
    if extractor is None or not extractor.is_file():
        return fail("kernel source signature extractor is missing")

    try:
        with tempfile.TemporaryDirectory() as temp:
            temp_dir = Path(temp)
            tar_path = temp_dir / "modules.tar"
            with tar_path.open("wb") as tar_output:
                decompression = subprocess.run(
                    ["zstd", "-q", "-d", "-c", str(build_dir / "modules.tar.zst")],
                    stdout=tar_output,
                    stderr=subprocess.PIPE,
                    check=False,
                )
            if decompression.returncode != 0:
                return fail(
                    "cannot decompress module catalog: "
                    + decompression.stderr.decode("utf-8", "replace").strip()
                )
            with tarfile.open(tar_path, "r:") as archive:
                modules = [
                    member
                    for member in archive.getmembers()
                    if member.isfile() and member.name.endswith(".ko.zst")
                ]
                if len(modules) != modules_archive.get("total_modules"):
                    return fail(
                        f"module count mismatch: manifest={modules_archive.get('total_modules')} "
                        f"archive={len(modules)}"
                    )
                if not modules:
                    return fail("module catalog is empty")

                for index, member in enumerate(modules):
                    module_name = Path(member.name).name.removesuffix(".ko.zst")
                    compressed_path = temp_dir / f"module-{index}.ko.zst"
                    signed_path = temp_dir / f"module-{index}.ko"
                    unsigned_path = temp_dir / f"module-{index}.unsigned.ko"
                    pkcs7_path = temp_dir / f"module-{index}.pkcs7.der"
                    payload_path = temp_dir / f"module-{index}.payload"
                    module_stream = archive.extractfile(member)
                    if module_stream is None:
                        return fail(f"cannot read module archive entry: {member.name}")
                    compressed_path.write_bytes(module_stream.read())
                    decompression = subprocess.run(
                        [
                            "zstd",
                            "-q",
                            "-d",
                            "-f",
                            str(compressed_path),
                            "-o",
                            str(signed_path),
                        ],
                        capture_output=True,
                        check=False,
                    )
                    if decompression.returncode != 0:
                        return fail(
                            f"cannot decompress {module_name}: "
                            + decompression.stderr.decode("utf-8", "replace").strip()
                        )
                    vermagic = subprocess.run(
                        ["modinfo", "-F", "vermagic", str(signed_path)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if vermagic.returncode != 0 or not vermagic.stdout.startswith(build_id):
                        return fail(f"vermagic mismatch for {module_name}")

                    descriptor = subprocess.run(
                        ["perl", str(extractor), "-d", str(signed_path)],
                        capture_output=True,
                        check=False,
                    )
                    if descriptor.returncode != 0 or not descriptor.stdout:
                        return fail(f"{module_name} has no X.509 signature descriptor")
                    pkcs7 = subprocess.run(
                        ["perl", str(extractor), "-s", str(signed_path)],
                        capture_output=True,
                        check=False,
                    )
                    unsigned_run = subprocess.run(
                        ["perl", str(extractor), "-0", str(signed_path)],
                        capture_output=True,
                        check=False,
                    )
                    if pkcs7.returncode != 0 or unsigned_run.returncode != 0:
                        return fail(f"cannot extract signature for {module_name}")
                    unsigned_path.write_bytes(unsigned_run.stdout)
                    pkcs7_path.write_bytes(pkcs7.stdout)
                    verification = subprocess.run(
                        [
                            "openssl",
                            "cms",
                            "-verify",
                            "-binary",
                            "-inform",
                            "DER",
                            "-in",
                            str(pkcs7_path),
                            "-content",
                            str(unsigned_path),
                            "-certfile",
                            str(cert),
                            "-noverify",
                            "-out",
                            str(payload_path),
                        ],
                        capture_output=True,
                        check=False,
                    )
                    if verification.returncode != 0:
                        return fail(
                            f"{module_name} X.509 signature verification failed: "
                            + verification.stderr.decode("utf-8", "replace").strip()
                        )
    except (OSError, tarfile.TarError, subprocess.SubprocessError) as error:
        return fail(f"cannot validate module catalog: {error}")

    try:
        manifest_bytes = (build_dir / "manifest.json").read_bytes()
        signature = (build_dir / "manifest.json.sig").read_bytes()
        public_key = serialization.load_pem_public_key(
            (build_dir / "ed25519-public.pem").read_bytes()
        )
        public_key.verify(signature, manifest_bytes)
    except Exception as error:
        return fail(f"Ed25519 manifest verification failed: {error}")

    try:
        x509_cert = x509.load_pem_x509_certificate(cert.read_bytes())
        openssl_cert = subprocess.run(
            ["openssl", "verify", "-CAfile", str(cert), str(cert)],
            capture_output=True,
            text=True,
            check=False,
        )
        if openssl_cert.returncode != 0:
            return fail("X.509 self-signature verification failed")
        if x509_cert.subject != x509_cert.issuer:
            return fail("X.509 certificate is not self-issued")
        subject = x509_cert.subject.rfc4514_string()
        if "CN=Koma OS " not in subject:
            return fail(f"X.509 certificate subject is stale: {subject}")
    except Exception as error:
        return fail(f"invalid X.509 certificate: {error}")

    print("[PASS] kernel-builder-artifacts")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
