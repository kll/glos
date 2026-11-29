image_name := "localhost/gelatinous-cosmic"
tag := env_var_or_default("IMAGE_TAG", "dev")

default:
    @just --list

build:
    IMAGE_NAME={{ image_name }} IMAGE_TAG={{ tag }} ./scripts/build-image.sh

build-debug:
    ENABLE_SSHD=1 IMAGE_NAME={{ image_name }} IMAGE_TAG=vm-test ./scripts/build-image.sh

disk ref="localhost/gelatinous-cosmic:vm-test":
    ./scripts/build-disk.sh {{ ref }}

boot-vm disk="output/bootable.raw":
    ./scripts/boot-vm.sh {{ disk }}

verify-vm disk="output/bootable.raw":
    ./scripts/verify-vm.sh {{ disk }}
