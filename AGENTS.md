# Repo Notes

- This repo builds custom **COSMIC** `bootc` OS images on top of **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`).
- Read `docs/design.md` before making architectural decisions.
- **No BlueBuild, no BuildStream, no GNOME Shell.** Images are built with plain `Containerfile`s, RPMs, and `bootc`.
- **GitLab-native:** Use `.gitlab-ci.yml`, GitLab Container Registry (`registry.gitlab.com/...`), and GitLab CI OIDC/Cosign — not GitHub Actions or `ghcr.io` (except when consuming upstream images like `ghcr.io/ublue-os/brew` or `ghcr.io/projectbluefin/common`).
- Keep `main` scoped to the current milestone in `docs/design.md`; do not split out a separate package-factory repo or kernel cache until the base COSMIC image builds and boots cleanly.

# Build & Layer Discipline

- Build locally with `podman` (never Docker, to avoid image-store layer/bootc limitations).
- Keep `Containerfile` layers lean: fold related `RUN` steps, bind-mount build-only inputs (`RUN --mount=type=bind,...`) so repos/toolchains never enter committed layers, and declare frequently changing `ARG`s (like version/commit/labels) as late as possible to preserve layer caching.
- Pin external base and helper images by `@sha256:` digest.
- Clean build-time `/var` and `/boot` residue before finishing an image, and gate every image build on `bootc container lint --fatal-warnings`.
- Keep the image **Flatpak-first** for end-user apps; install RPMs on the host only for OS plumbing, desktop session/shell components, and hardware/driver support.

# Validation

- Every meaningful image change must pass `bootc container lint --fatal-warnings`.
- Verify bootable behavior in a local QEMU VM (`bootc install to-disk` -> boot with QEMU) rather than assuming a green container build boots to `cosmic-greeter` / COSMIC.
- Keep SELinux in **Enforcing** mode on installed systems; do not disable SELinux to work around policy issues without investigating and documenting the root cause.

# Upstream & Documentation

- Fedora Hummingbird and `projectbluefin/utah` are pre-alpha and move fast. Verify current `projectbluefin/utah`, Hummingbird, `bootc`, and COSMIC packaging conventions against upstream before assuming from memory.
- Prefer short inline comments in `Containerfile`, `Justfile`, and scripts to explain non-obvious workarounds or upstream issues. Only add standalone docs in `docs/` when a topic needs longer explanation.

# Git & Merge Requests

- Before the first `git push` or opening an MR, check `git branch --show-current`. If the branch still has a generic or exploratory auto-generated name (e.g., from an initial planning prompt) that does not describe the actual changes, rename it locally (`git branch -m <old> <new>`) to a short, descriptive slug (such as `t3/milestone-2a`) before pushing or creating the MR.
