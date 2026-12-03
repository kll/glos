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
