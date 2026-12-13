# Physical Hardware Validation Guide

Bare-metal test checklist for validating Gelatinous OS (`work`, `gaming`, and `gaming-nvidia`) on physical AMD, Intel, and NVIDIA Turing+ machines using the Ventoy-compatible UEFI hybrid `.iso` (or ADR-0001 raw install medium).

## 1. Build & Prepare the Install Media

Requires rootless `podman`, `qemu-system-x86_64`, `/dev/kvm`, `/usr/libexec/virtiofsd`, `xorriso`, `mksquashfs` (`squashfs-tools`), and `python3` (plus optional `just`) on your build host.

Build the desired flavor locally (or start directly from a CI-published image, including branch `:test-<slug>` prereleases) to produce `output/iso/gelatinous-<flavor>-installer.iso`:

```bash
# With `just` (one command):
just iso-from-registry                 # fastest: wraps ghcr.io/kll/glos/work:latest
just iso-from-registry gaming          # or gaming-nvidia
just iso-from-registry gaming-nvidia test-<slug>   # wrap a prerelease branch test image
just iso                               # or build from local source (work|gaming|gaming-nvidia)

# Explicit commands without `just` (example: work flavor from local source):
./scripts/build-image.sh work
./iso/raw/build-installer-image.sh work dev
./iso/raw/build-iso.sh localhost/gelatinous-work-installer:dev output/iso/gelatinous-work-installer.iso
```

*(Note: Freshly installed ADR-0001 systems carry the installer layer (`gnome-setup`, GTK4 runtime libs, `systemd-sysinstall`) until the first `bootc upgrade` / `uupd` switches them cleanly to `TARGET_IMGREF`.)*

### Option A — Copy to a Ventoy USB Drive (Recommended)

Copy `output/iso/gelatinous-<flavor>-installer.iso` onto your Ventoy USB partition (`rsync -h --progress ... /run/media/$USER/Ventoy/` or `cp`, then `sync`) and select **Boot in normal mode** in Ventoy (verified on `1.1.19`; `build-iso.sh` prints the exact byte count and SHA-256 of each build).

On Ventoy boots, `gelatinous-live-iso` removes Ventoy's dracut `pre-pivot` hooks before `switch_root` so `/etc` keeps its SELinux `etc_t` label (avoiding `tmpfs_t` denials during `gelatinous-live-setup`). When booting under UEFI Secure Boot via Ventoy, Ventoy's MOK also alters live PCR 7: the installer automatically detects Ventoy, enrolls a temporary PCR 0 TPM2 unlock token during installation, and upgrades it to bare-metal PCR 7 on first reboot via `gelatinous-tpm2-reenroll.service`. *(Wait for `Finished gelatinous-tpm2-reenroll.service` automatically in the background; no manual step needed.)*

### Option B — Flash Directly to a USB Drive (`dd`)

Write the `.iso` directly to a USB block device (`lsblk` to confirm the target device, replacing `/dev/sdX`):

```bash
sudo dd if=output/iso/gelatinous-work-installer.iso of=/dev/sdX bs=4M oflag=direct status=progress
sync
```

*(Alternatively, `iso/raw/build-raw-image.sh` can build an uncompressed GPT `.raw` medium directly.)*

## 2. Firmware, Live Boot, & ADR-0001 Installation

1. **Firmware settings:**
   - **`work`:** Enable **UEFI Secure Boot** (standard Microsoft/Fedora third-party UEFI CA keys; no custom MOK required outside Ventoy's own Ventoy MOK) and **TPM 2.0**.
   - **`gaming` / `gaming-nvidia`:** Supports **UEFI Secure Boot** whenever Universal Blue's `ublue kernel` MOK is enrolled in UEFI NVRAM (machines that previously ran Bazzite, Bluefin, Aurora, or another Universal Blue image already have it enrolled). On fresh machines without that MOK enrolled, either run `ujust enroll-secure-boot-key` (from `work` before switching, or after booting with Secure Boot temporarily disabled) or disable Secure Boot.
2. **Live boot & installation (`gnome-setup`):** Boot the `.iso` (via Ventoy or UEFI USB). Select `Gelatinous OS Live (try or install)`, confirm it boots into COSMIC Wayland (`liveuser`) with Google Chrome on the dock, working Wi-Fi, `.local` mDNS, and autostarts **gnome-setup**:
   - Step through **Welcome** (Language), **Keyboard Layout**, **Prerelease Warning / EULA**, and click **Install Now** on **Welcome Gelatinous OS** (`glos-logo` slime mascot). *(You can click **Try Gelatinous OS** or launch **Google Chrome** from the dock in live mode to test Wi-Fi, browsing, and `.local` mDNS first.)*
3. **Install modes:**
   - **Encrypted + TPM 2.0 (default when UEFI Secure Boot is enabled):** Leave *Encrypt Disk* enabled, select the target NVMe/SATA disk (`gelatinous-sysinstall-post` persists `/etc/localtime`, locale, keymap, unique filesystem UUIDs, and `/EFI/BOOT/fbx64.efi`), and record/save the recovery key & QR code on **Back Up Recovery Key**, then click **Reboot**. *(Note: Automatic PCR 7 TPM2 unlock is only enabled when UEFI Secure Boot is active; with Secure Boot disabled, the installer prompts for a user disk passphrase plus recovery key instead. On first boot, `gelatinous-luks-guard.service` verifies no empty-passphrase keyslot was left behind by an interrupted setup.)*
   - **Unencrypted (optional pass):** Toggle *Encrypt Disk* off and confirm the target boots without `/etc/crypttab` or `rd.luks.uuid`.

## 3. First Boot (`cosmic-initial-setup` OEM), TPM2 Unlock, & Login

1. Remove the USB drive and power on the installed machine:
   - With TPM 2.0 enrolled (PCR 7 directly, or PCR 0 -> PCR 7 via `gelatinous-tpm2-reenroll.service` after a Ventoy install), confirm the system unlocks unattended without prompting for a recovery key.
   - Confirm first boot launches **COSMIC Initial Setup (`cosmic-initial-setup`)** in OEM mode (`UID 984`), allowing Accessibility, Wi-Fi, Language, Keyboard Layout, **Create your account** (Full name, User name, Password, Gelatinous avatar), **Timezone and location**, **Personalize appearance**, **Layout configuration**, **Workspaces for your workflow**, **New keyboard shortcuts**, and **Fast and efficient** (Launcher).
   - After clicking **Finish**, confirm `gelatinous-oem-handoff.service` transfers OEM settings to your new `UID 1000` user, `greetd` transitions automatically to **`cosmic-greeter`**, and logging in lands cleanly on the COSMIC desktop with **Google Chrome** on the dock and no repeat initial setup wizard.
2. **Recovery key test:** Temporarily clear or disable TPM unlock (or test a TPM-less boot / `systemd-cryptenroll` check), verify the graphical Plymouth LUKS prompt (`watermark.png` slime mascot) accepts the saved recovery key, and confirm normal `cosmic-greeter` login.

## 4. Hardware Matrix Checks

### Common (All Flavors & Vendors)

- **Wi-Fi, Bluetooth, Chrome, mDNS, & Audio:** Associate to WPA2/WPA3 Wi-Fi, launch Google Chrome from the dock, verify `.local` mDNS resolution (`resolvectl mdns` shows `Global: resolve` and `Link ... resolve`, `resolvectl status` shows `mDNS=resolve`, `avahi-daemon.service` is active, and Chrome reaches a local `<host>.local` service), pair a Bluetooth device, play audio over speakers/headset/HDMI, and verify `pipewire` / `wireplumber` sinks.
- **Suspend / Resume:** Suspend via COSMIC power menu (`systemctl suspend`), wake after 30s, verify display, Wi-Fi, and USB/Bluetooth recover cleanly without kernel oopses or GPU hangs.
- **Security & Bootc:** Confirm SELinux `Enforcing`, zero unexpected AVC denials, Secure Boot (`work`), TPM2 PCR 7 slot (`cryptsetup luksDump`), `bootc status`, and `ujust --list`.

### AMD / Intel (Radeon / Arc / Iris)

- Verify `amdgpu` or `i915`/`xe` DRM/Mesa Vulkan (`vulkaninfo --summary`), Wayland VRR/fractional scaling in COSMIC Settings, VA-API decode, and Steam / Proton launch on `gaming`.

### NVIDIA Turing+ (`gaming-nvidia`)

- Verify open kernel modules loaded (`nvidia`, `nvidia-modeset`, `nvidia-drm`, `nvidia-uvm`), `nvidia-smi`, `nvidia-device-nodes.service`, and `nvidia-cdi-refresh.service` (`nvidia-ctk cdi list`).
- Verify `libva-nvidia-driver` (`vainfo`), 32-bit `libGLX_nvidia.so.0` / `libEGL_nvidia.so.0`, hybrid/PRIME GPU switching (on Optimus laptops), native/Proton Steam launch, and suspend/resume (confirm `nvidia-suspend-nofreeze.conf` avoids VT deadlocks).

## 5. Diagnostic Capture Bundle

Run after login on the target hardware to capture a clean validation report:

```bash
{
  echo "=== HOST & KERNEL ==="
  uname -r
  cat /sys/kernel/security/lockdown
  mokutil --sb-state 2>/dev/null || true
  getenforce
  findmnt -nvo SOURCE,FSTYPE /sysroot
  cat /proc/cmdline
  echo "=== SYSTEMD & AVC ==="
  systemctl --failed --no-pager
  journalctl -b --no-pager | grep -E "avc:\s+denied|FILE CORRUPTED" || echo "none"
  echo "=== BOOTC, TPM2, & FIRMWARE ==="
  bootc status
  efibootmgr
  lsblk -rnpo NAME,FSTYPE,UUID
  lsmod | grep -E "^(nvidia|amdgpu|i915|xe|iwlwifi|mt79|rtw|btusb|tpm)" || true
  echo "=== GRAPHICS & CONTAINERS ==="
  command -v nvidia-smi >/dev/null && nvidia-smi || true
  command -v vulkaninfo >/dev/null && vulkaninfo --summary 2>/dev/null | head -n 40 || true
  podman info --format "rootless={{.Host.Security.Rootless}}"
} | tee gelatinous-hw-report.txt
```
