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

On Ventoy boots, `gelatinous-live-iso` removes Ventoy's dracut `pre-pivot` hooks before `switch_root` so `/etc` keeps its SELinux `etc_t` label (avoiding `tmpfs_t` denials during `gelatinous-live-setup`). When booting under UEFI Secure Boot via Ventoy or a MOK-signed live ISO (where live GRUB uses the Gelatinous MOK while the installed ESP uses upstream Fedora-signed GRUB), live PCR 7 differs from installed PCR 7: the installer automatically enrolls a temporary PCR 0 TPM2 unlock token during installation and upgrades it to bare-metal PCR 7 on first reboot via `gelatinous-tpm2-reenroll.service`. *(Wait for `Finished gelatinous-tpm2-reenroll.service` automatically in the background; no manual step needed.)*

### Option B — Flash Directly to a USB Drive (`dd`)

Write the `.iso` directly to a USB block device (`lsblk` to confirm the target device, replacing `/dev/sdX`):

```bash
sudo dd if=output/iso/gelatinous-work-installer.iso of=/dev/sdX bs=4M oflag=direct status=progress
sync
```

*(Alternatively, `iso/raw/build-raw-image.sh` can build an uncompressed GPT `.raw` medium directly.)*

## 2. Firmware, Live Boot, & ADR-0001 Installation

1. **Firmware settings:**
   - **CI releases, all flavors** — Enable Secure Boot and TPM 2.0. On a fresh machine without the Gelatinous MOK enrolled, booting the ISO (direct `dd` USB or Ventoy **normal mode**) automatically launches **MokManager**: select **Enroll key from disk** → **`GLOS-EFI`** → **`ENROLL_GELATINOUS_MOK.cer`** → **Continue** → **Yes** → **Reboot** (see [secure-boot.md](secure-boot.md) to verify the fingerprint or enroll manually via `mokutil` / the GRUB menu entry). Local builds without `MOK_SIGNED=1` retain the upstream kernel authorities.
2. **Live boot & installation (`gnome-setup`):** Boot the `.iso` (via Ventoy or UEFI USB). Select `Gelatinous OS Live (try or install)`, confirm it boots into COSMIC Wayland (`liveuser`) with Google Chrome on the dock, working Wi-Fi, `.local` mDNS, and autostarts **gnome-setup**:
   - Step through **Welcome** (Language), **Keyboard Layout**, **Prerelease Warning / EULA**, and click **Install Now** on **Welcome Gelatinous OS** (`glos-logo` slime mascot). *(You can click **Try Gelatinous OS** or launch **Google Chrome** from the dock in live mode to test Wi-Fi, browsing, and `.local` mDNS first.)*
3. **Install modes:**
   - **Encrypted + TPM 2.0 (default when UEFI Secure Boot is enabled):** Leave *Encrypt Disk* enabled, select the target NVMe/SATA disk (`gelatinous-sysinstall-post` persists `/etc/localtime`, locale, keymap, unique filesystem UUIDs, and `/EFI/BOOT/fbx64.efi`), and record/save the recovery key & QR code on **Back Up Recovery Key**, then click **Reboot**. *(Note: Automatic PCR 7 TPM2 unlock is only enabled when UEFI Secure Boot is active; with Secure Boot disabled the installer prompts for a user disk passphrase plus recovery key instead. On first boot, `gelatinous-luks-guard.service` verifies no empty-passphrase keyslot was left behind by an interrupted setup.)*
   - **Unencrypted (optional pass):** Toggle *Encrypt Disk* off and confirm the target boots without `/etc/crypttab` or `rd.luks.uuid`.

## 3. First Boot (`cosmic-initial-setup` OEM), TPM2 Unlock, & Login

1. Remove the USB drive and power on the installed machine:
   - With TPM 2.0 enrolled (PCR 7 directly, or PCR 0 -> PCR 7 via `gelatinous-tpm2-reenroll.service` after a Ventoy or MOK-signed ISO install), confirm the system unlocks unattended without prompting for a recovery key.
   - Confirm first boot launches **COSMIC Initial Setup (`cosmic-initial-setup`)** in OEM mode (`UID 984`), allowing Accessibility, Wi-Fi, Language, Keyboard Layout, **Create your account** (Full name, User name, Password, Gelatinous avatar), **Timezone and location**, **Personalize appearance**, **Layout configuration**, **Workspaces for your workflow**, **New keyboard shortcuts**, and **Fast and efficient** (Launcher).
   - After clicking **Finish**, confirm `gelatinous-oem-handoff.service` transfers OEM settings to your new `UID 1000` user, `greetd` transitions automatically to **`cosmic-greeter`**, and logging in lands cleanly on the COSMIC desktop with **Google Chrome** on the dock and no repeat initial setup wizard.
2. **Recovery key test:** Temporarily clear or disable TPM unlock (or test a TPM-less boot / `systemd-cryptenroll` check), verify the graphical Plymouth LUKS prompt (`watermark.png` slime mascot) accepts the saved recovery key, and confirm normal `cosmic-greeter` login.

### Encrypted flavor switching

Use [signed releases](secure-boot.md#switching-between-signed-flavors) from
the same build. After enrolling the production MOK and setting up TPM unlock,
reboot Work, switch to Gaming, then roll back to Work. Keep firmware and
Secure Boot settings unchanged. At each login, record whether the disk
unlocked without a recovery prompt and run these checks locally.

```bash
sudo bootc status
uname -r
mokutil --sb-state
sudo mokutil --test-key /usr/share/gelatinous/secure-boot/gelatinous.der
sudo cat /sys/kernel/security/lockdown
sudo cat /sys/class/tpm/tpm0/pcr-sha256/7
sudo journalctl -b -o cat --no-pager -u 'systemd-cryptsetup@*'
```

Confirm the intended deployment booted with Secure Boot enabled and kernel
lockdown active. Compare PCR 7 locally across all three boots. Automatic
unlock alone is inconclusive if multiple TPM enrollments are present.

**Milestone 3C result.** On physical hardware, production build
[`d6ff8af4`](https://github.com/kll/glos/commit/d6ff8af4599ccc42ed16a35abbd3218062d9163e)
passed the following checks after a one-time recovery unlock and PCR 7
reenrollment. Work and Gaming ran different kernels with identical SHA-256
PCR 7 measurements and integrity lockdown active.

| Transition | Operation | Result |
| --- | --- | --- |
| Work → Work | Reboot | Unattended unlock |
| Work → Gaming | `bootc switch` | Unattended unlock |
| Gaming → Work | `bootc rollback` to the existing Work deployment | Unattended unlock |

The return trip exercised the existing deployment. A fresh reverse switch
and physical NVIDIA module loading remain separate tests.

The old TPM policy mismatch disappeared after enrollment cleanup. An
intermittent `Esys_Unseal` error (`0x00000128`, `TPM2_RC_PCR_CHANGED`)
also appeared on successful boots. It indicates a PCR changed during the
operation and does not identify which PCR changed.
[systemd retries this condition](https://github.com/systemd/systemd/blob/main/src/shared/tpm2-util.c).
If unlock fails or prompts for recovery, check the booted image, Secure
Boot state, PCR 7 and cryptsetup journal before changing any keyslots.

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

Run after login on the target hardware. Keep the raw report private. For
public issues, summarize the results and omit identifiers, disk UUIDs,
firmware entries, PCR values, TPM metadata and unredacted logs.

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

## Backlight controls

Run `ujust backlight-info` as the desktop user. On each kernel family with SELinux
enforcing, check cold boot, post-login USB reconnect, and suspend/resume. For the
05ac:9226 Cinema Display, connect USB as well as video. Verify appledisplay binds
before login, compare COSMIC with actual_brightness, move the slider and restore it.
Check that camera and audio still work. Check the journal for denials and failed
units. A system without the display should complete the oneshot without loading
the driver. Mask gelatinous-apple-cinema-bind.service to opt out.

For VIA, use a wired keyboard with protocol 12 or 13 and an unnumbered 32-byte
QMK raw HID interface. The bridge prefers RGB matrix (3), LED matrix (5),
backlight (1), then RGBLight (2). Override this by putting a single channel
number, `auto` or `off` in `/etc/gelatinous/via-backlight.d/1480-6461.conf`
(replace with lowercase vendor-product IDs). Reconnect to apply. Mask
`gelatinous-via-backlight@.service` to opt out globally. Avoid simultaneous
VIA editor use. The bridge writes volatile brightness only. Firmware shortcuts
may leave the reported value stale.

Test the RK61 slider with other keyboard lights absent, then with a second
keyboard or a laptop backlight. Compare UPower enumeration, individual LED
values and which lights the COSMIC slider changes. Separate sliders are not
guaranteed. Verify that unplugging one keyboard removes only its LED, that
unrelated USB devices do not leave workers running, and that replug after login
works without an applet restart. Verify display and keyboard with and without
USB present at boot. Check suspend/resume, upgrade and rollback on each flavor.
