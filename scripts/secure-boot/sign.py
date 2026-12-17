#!/usr/bin/env python3
"""Produce public replacement files and bind each to the exact RPM/base payload."""
import hashlib
import lzma
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

MAGIC = b"~Module signature appended~\n"
MODULES = ["nvidia" + suffix + ".ko.xz" for suffix in
           ("", "-modeset", "-uvm", "-drm", "-peermem")]


def run(*args, data=None):
    return subprocess.run(args, input=data, stdout=subprocess.PIPE, check=True).stdout


def split_module(blob):
    if not blob.startswith(b"\x7fELF") or not blob.endswith(MAGIC):
        raise ValueError("Expected a signed ELF module")
    body = blob[:-len(MAGIC)]
    size = int.from_bytes(body[-4:], "big")
    if body[-12:-4] != bytes.fromhex("0000020000000000") or not 0 < size < len(body)-12:
        raise ValueError("Invalid module signature trailer")
    return body[:-12-size], body[-12-size:-12]


def sign_module(src, dest, key, cert, tmp):
    payload, _ = split_module(lzma.decompress(src.read_bytes()))
    sig = run("openssl", "cms", "-sign", "-binary", "-noattr", "-nocerts",
              "-md", "sha256", "-signer", cert, "-inkey", key, "-outform", "DER", data=payload)
    trailer = struct.pack(">BBBBB3xI", 0, 0, 2, 0, 0, len(sig))
    dest.write_bytes(lzma.compress(payload + sig + trailer + MAGIC, check=lzma.CHECK_CRC32))
    content, signature = split_module(lzma.decompress(dest.read_bytes()))
    (tmp / "payload").write_bytes(content)
    run("openssl", "cms", "-verify", "-binary", "-inform", "DER", "-nointern",
        "-certfile", cert, "-noverify", "-content", tmp / "payload", "-out", os.devnull,
        data=signature)


def pe_sig_dir(path):
    pe = path.read_bytes()
    offset = struct.unpack_from("<I", pe, 60)[0]
    return pe, struct.unpack_from("<II", pe, offset + 24 + 144)


def sign_pe(src, dest, key, cert, tmp):
    unsigned = tmp / f"unsigned-{src.name}"
    shutil.copyfile(src, unsigned)
    # Strip every upstream Authenticode signature (Fedora dual-signs GRUB).
    for _ in range(8):
        _, (start, size) = pe_sig_dir(unsigned)
        if not start and not size:
            break
        run("sbattach", "--remove", unsigned)
    else:
        raise ValueError(f"Too many PE signatures on {src.name}")
    run("sbsign", "--key", key, "--cert", cert, "--output", dest, unsigned)
    run("sbverify", "--cert", cert, dest)
    # Appending a second authority could leave shim using the upstream signer.
    pe, (start, size) = pe_sig_dir(dest)
    length = struct.unpack_from("<I", pe, start)[0]
    if not start or not length or size != (length + 7) & ~7:
        raise ValueError("Expected exactly one PE signature")


def main(src, out):
    secret = os.environ.pop("MOK_KEY", "")
    password = os.environ.pop("MOK_PASSWORD", "")
    test = sys.argv[1] == "test"
    if not test and (sys.argv[1] != "release" or not secret or not password):
        sys.exit("Release requires an encrypted MOK_KEY and MOK_PASSWORD")
    out.mkdir()
    with tempfile.TemporaryDirectory() as temp:
        tmp = Path(temp)
        key, cert = tmp / "key", tmp / "cert"
        if test:
            run("openssl", "req", "-new", "-x509", "-newkey", "rsa:4096", "-nodes",
                "-days", "7", "-subj", "/CN=Gelatinous disposable CI MOK",
                "-addext", "extendedKeyUsage=codeSigning", "-addext", "basicConstraints=critical,CA:FALSE",
                "-keyout", key, "-out", cert)
        else:
            if not secret.startswith("-----BEGIN ENCRYPTED PRIVATE KEY-----"):
                sys.exit("Expected encrypted PKCS#8 PEM")
            (tmp / "encrypted").write_text(secret)
            run("openssl", "pkey", "-in", tmp / "encrypted", "-passin", "stdin",
                "-out", key, data=password.encode())
            run("openssl", "x509", "-inform", "DER", "-in", "signing/gelatinous.der", "-out", cert)
        run("openssl", "x509", "-in", cert, "-checkend", "86400", "-noout")
        if run("openssl", "x509", "-in", cert, "-pubkey", "-noout") != run("openssl", "pkey", "-in", key, "-pubout"):
            sys.exit("Signing key does not match certificate")
        run("openssl", "x509", "-in", cert, "-outform", "DER", "-out", out / "gelatinous.der")
        expected = ["work", "gaming", "grubx64.efi", *MODULES]
        if {p.name for p in src.iterdir()} != set(expected):
            sys.exit("Unexpected Secure Boot payload set")
        for name in expected:
            source = src / name
            if not source.is_file() or source.is_symlink():
                sys.exit("Invalid signing input")
            (sign_module if name in MODULES else sign_pe)(source, out / name, key, cert, tmp)
            (out / (name + ".sha256")).write_text(hashlib.sha256(source.read_bytes()).hexdigest()+"\n")


if __name__ == "__main__":
    main(Path(sys.argv[2]), Path(sys.argv[3]))
