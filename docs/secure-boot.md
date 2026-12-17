# Milestone 3C — Gelatinous Secure Boot signing

Work and Gaming previously used different kernel signing authorities. Both
kernels could pass Secure Boot while producing different PCR 7 measurements,
so a TPM policy enrolled on one flavor could require recovery on the other.
Production builds sign both kernels with the same Gelatinous Machine Owner
Key (MOK). Firmware, revocation lists, shim or boot policy changes can still
require recovery. Keep an offline recovery key.

## Test on a branch

PRs run the signing and build path without publishing. A manual branch run can
publish Cosign-signed prerelease tags. Each run uses one disposable certificate
across flavors and exports it as `enrollment-certificate`. Use an isolated VM.
Never enroll a PR certificate on a production machine. A new run uses a new key.

For a local rehearsal, install Podman, libarchive (`bsdtar`), OpenSSL,
sbsigntools, Python 3 and virt-firmware (`virt-fw-vars`) plus the repo's VM
prerequisites. Use a clean checkout and run from its root. Only public
artifacts go in `signing/payload`. Move old test outputs aside before repeating.

```bash
mkdir -p output
scripts/secure-boot/extract.sh output/unsigned
scripts/secure-boot/test-release.sh output/unsigned
python3 scripts/secure-boot/sign.py test output/unsigned signing/payload
(cd signing/payload && sha256sum * > SHA256SUMS)
export MOK_SIGNED=1 MOK_CERT="$PWD/signing/payload/gelatinous.der"
for f in work gaming gaming-nvidia; do
    ENABLE_SSHD=1 IMAGE_TAG=mok-test scripts/build-image.sh "$f"
    ALLOW_SSHD=1 scripts/test-image-contract.sh "$f" "localhost/gelatinous-$f:mok-test"
done
INJECT_SSH_KEY=1 OUT_DIR=output/mok-work scripts/build-disk.sh localhost/gelatinous-work:mok-test
scripts/verify-vm.sh --secure-boot --flavor work output/mok-work/bootable.raw
iso/raw/build-installer-image.sh work mok-test
VM_DEBUG=1 iso/raw/build-raw-image.sh localhost/gelatinous-work-installer:mok-test output/mok-iso/work.raw
TARGET_SIZE=32G SWITCH_IMAGE=localhost/gelatinous-gaming:mok-test \
    scripts/verify-installer-e2e.sh --secure-boot --flavor work output/mok-iso/work.raw
```

The VM helper seeds only the guest's OVMF variable store. The encrypted test
keeps the same swtpm state, boots the other kernel, checks PCR 7 and rolls
back. The test images with SSH enabled must stay local. Without `MOK_SIGNED=1`
local builds keep upstream signatures.

## Before merging or publishing production images

1. Create an encrypted RSA key on a trusted machine outside the checkout.
   Keep a separate offline backup of the key and its passphrase. Use a
   single-line passphrase. Commit only the public DER certificate to
   `signing/gelatinous.der`. Verify its fingerprint independently.

   ```bash
   umask 077
   openssl req -new -x509 -newkey rsa:4096 -sha256 -days 3650 \
       -subj '/CN=Gelatinous OS Secure Boot/' \
       -addext 'basicConstraints=critical,CA:FALSE' \
       -addext 'keyUsage=critical,digitalSignature' \
       -addext 'extendedKeyUsage=codeSigning' \
       -keyout gelatinous.key -outform DER -out gelatinous.der
   openssl x509 -inform DER -in gelatinous.der -noout -fingerprint -sha256
   ```

2. In GitHub Settings → Environments create `secure-boot-signing`. Under
   selected deployment branches **only allow the branch main**, with no
   tag rules, reviewers or wait timer. Set environment secrets `MOK_KEY`
   (encrypted PKCS#8 PEM including header and footer) and `MOK_PASSWORD`.
   Keep both out of repository and organization secrets. Leave
   `secure-boot-test` empty. A main release fails if credentials or the
   matching public certificate are missing. Protect workflow, signer and
   certificate changes. Any code authorized to use this environment can
   access both secrets. Rotate the key if the signing job is compromised.
3. Require `Static checks` and `Build & test images` on main, enable GitHub
   auto-merge and the Renovate App. Compatible OGC / NVIDIA digest updates
   can merge automatically. A driver version change still needs the matching
   pinned NVIDIA installer and checksum. Workflow tooling stays under review.
   Once merged, main pushes and daily builds use the production MOK. The
   separate OIDC/Cosign job signs OCI digests.
4. **Enroll before booting signed releases.**
   - **Fresh installation from a CI-signed ISO (recommended):** Boot the ISO with
     Secure Boot enabled (direct `dd` USB or Ventoy **normal mode**). Because the
     ISO's `EFI/BOOT/grubx64.efi` is signed with the Gelatinous MOK and `efiboot.img`
     (`GLOS-EFI`) includes Fedora's `mmx64.efi` and `ENROLL_GELATINOUS_MOK.cer`,
     `shim` automatically launches **MokManager** on unenrolled machines (matching
     Ventoy's enrollment flow). Choose **Enroll key from disk** → **`GLOS-EFI`** →
     **`ENROLL_GELATINOUS_MOK.cer`** → **Continue** → **Yes** → **Reboot**.
     Verify the certificate fingerprint before confirming (`signing/gelatinous.der`).
     A manual **Enroll Gelatinous Secure Boot key (MOK)** entry is also included in
     the ISO's GRUB menu. During encrypted installation from a MOK-signed ISO, the
     installer stages a temporary PCR 0 TPM2 slot and upgrades it to bare-metal
     PCR 7 automatically on first installed boot via `gelatinous-tpm2-reenroll.service`
     (since the installed system boots with upstream Fedora-signed GRUB).
   - **Existing Linux host (before automatic updates reach a signed release):**
     Verify the public certificate fingerprint, run
     `sudo mokutil --import gelatinous.der`, choose a one-time password and
     confirm enrollment in MokManager on reboot. Check with
     `mokutil --test-key gelatinous.der`. Keep existing keys for rollback. Avoid
     updates on machines still waiting for enrollment.
5. Boot the signed deployment with recovery available. Check Secure Boot,
   the booted digest, lockdown and PCR 7. If the original TPM enrollment
   no longer unlocks, after verifying the new boot state add a PCR 7
   enrollment using the recovery key and the actual LUKS device shown by
   `lsblk -f`. For example, set `LUKS_DEVICE` to the encrypted root partition
   and run `sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7:sha256 "$LUKS_DEVICE"`.
   Preserve the recovery and old rollback slots. Test unattended reboot,
   switch and rollback before retiring old trust. On NVIDIA hardware also check `modinfo -F signer nvidia`,
   `nvidia-smi` and the kernel journal for rejection of module signatures.

## Switching between signed flavors

Start with `sudo bootc status`. Compare the desired release with the booted,
staged and rollback deployments. Keep the recovery key available for each
reboot, especially when first moving to the Gelatinous signing authority.

- **Deploy a different image.** For example, run
  `sudo bootc switch ghcr.io/kll/glos/gaming:latest` from Work. Check
  `sudo bootc status` for the intended staged image before rebooting.
- **Return to the existing rollback image.** Composefs can reject a switch
  with `same fs-verity digest as the existing Some(Rollback) deployment`.
  Confirm the rollback image is the exact release you want. A matching
  flavor name alone is insufficient because `latest` can move.
  [`sudo bootc rollback`](https://bootc.dev/bootc/man/bootc-rollback.8.html)
  selects that deployment for the next boot, discards any staged update
  and restores the previous deployment's view of `/etc`. Save any needed
  configuration changes before proceeding.

After the selected command succeeds, run `sudo systemctl reboot`. Follow
the [encrypted switching checks](hardware-validation.md#encrypted-flavor-switching)
to verify the booted release and compare PCR 7 across boots.

## Signing boundary

The extractor copies the pinned base kernel, base `grubx64.efi` (for ISO live
media), and unpacks the OGC and NVIDIA RPMs without running the supplier images.
A separate runner replaces the PE signatures and the NVIDIA modules' appended
PKCS#7 signatures and verifies each result. In-tree modules keep their
kernel-native signatures, and the RPM-owned installed GRUB under `/usr/lib/efi`
stays upstream-signed (the MOK-signed ISO copy lives separately at
`/usr/share/gelatinous/secure-boot/grubx64.efi`). The image build binds
replacements to SHA-256 hashes of the original files, regenerates the initramfs
and checks final bytes against the signed artifacts. It never receives a private
key. Pinning and validation do not guarantee benign upstream code. An
auto-merged kernel update is a trust decision.
