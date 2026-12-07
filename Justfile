image_name := "localhost/gelatinous"
tag := env("IMAGE_TAG", "dev")

default:
    @just --list

check:
    ./scripts/check-static.sh

test-contract flavor="work" ref="localhost/gelatinous-work:dev":
    ./scripts/test-image-contract.sh "{{ flavor }}" "{{ ref }}"

kernel-cache-tag:
    ./scripts/kernel-cache-tag.sh

build-kernel-cache:
    ./scripts/build-kernel-cache.sh

build flavor="work":
    IMAGE_NAME="{{ image_name }}-{{ flavor }}" IMAGE_TAG="{{ tag }}" ./scripts/build-image.sh "{{ flavor }}"

build-debug flavor="work":
    ENABLE_SSHD=1 IMAGE_NAME="{{ image_name }}-{{ flavor }}" IMAGE_TAG=vm-test ./scripts/build-image.sh "{{ flavor }}"

build-all: build-kernel-cache
    ./scripts/build-image.sh work
    ./scripts/build-image.sh gaming
    ./scripts/build-image.sh gaming-nvidia

disk ref="localhost/gelatinous-work:vm-test":
    ./scripts/build-disk.sh "{{ ref }}"

boot-vm disk="output/bootable.raw":
    ./scripts/boot-vm.sh "{{ disk }}"

verify-vm disk="output/bootable.raw":
    ./scripts/verify-vm.sh "{{ disk }}"

build-installer-image flavor="work" image_tag=tag:
    ./iso/raw/build-installer-image.sh "{{ flavor }}" "{{ image_tag }}"

build-installer-raw flavor="work":
    ./iso/raw/build-raw-image.sh "{{ image_name }}-{{ flavor }}-installer:{{ tag }}" "output/iso/gelatinous-{{ flavor }}-installer.raw"

build-installer-debug flavor="work":
    VM_DEBUG=1 ./iso/raw/build-raw-image.sh "{{ image_name }}-{{ flavor }}-installer:vm-test" "output/iso/gelatinous-{{ flavor }}-installer-debug.raw"

build-installer-iso flavor="work":
    ./iso/raw/build-iso.sh "{{ image_name }}-{{ flavor }}-installer:{{ tag }}" "output/iso/gelatinous-{{ flavor }}-installer.iso"

build-installer-iso-debug flavor="work":
    VM_DEBUG=1 ./iso/raw/build-iso.sh "{{ image_name }}-{{ flavor }}-installer:vm-test" "output/iso/gelatinous-{{ flavor }}-installer-debug.iso"

iso flavor="work":
    IMAGE_NAME="{{ image_name }}-{{ flavor }}" IMAGE_TAG="{{ tag }}" ./scripts/build-image.sh "{{ flavor }}"
    ./iso/raw/build-installer-image.sh "{{ flavor }}" "{{ tag }}"
    ./iso/raw/build-iso.sh "{{ image_name }}-{{ flavor }}-installer:{{ tag }}" "output/iso/gelatinous-{{ flavor }}-installer.iso"

iso-from-registry flavor="work" remote_tag="latest":
    podman pull "registry.gitlab.com/gelatinous/os/{{ flavor }}:{{ remote_tag }}"
    SOURCE_IMAGE="registry.gitlab.com/gelatinous/os/{{ flavor }}:{{ remote_tag }}" ./iso/raw/build-installer-image.sh "{{ flavor }}" "{{ tag }}"
    TARGET_IMGREF="registry.gitlab.com/gelatinous/os/{{ flavor }}:{{ remote_tag }}" ./iso/raw/build-iso.sh "{{ image_name }}-{{ flavor }}-installer:{{ tag }}" "output/iso/gelatinous-{{ flavor }}-installer.iso"

verify-installer disk="output/iso/gelatinous-work-installer-debug.raw":
    ./scripts/verify-installer-e2e.sh "{{ disk }}"

verify-installer-iso disk="output/iso/gelatinous-work-installer-debug.iso":
    ./scripts/verify-installer-e2e.sh "{{ disk }}"
