# Reuse the Python tools; machine and firmware settings stay in arch/targets.json.
.DEFAULT_GOAL := build

PYTHON ?= python3
ARCH ?= x86_64
CPUS ?= 2
QEMU_DISPLAY ?= gtk
QEMU_TMPDIR ?= /tmp

.PHONY: build build-all run test test-fs test-repro check help

build:
	$(PYTHON) tools/build.py "$(ARCH)"

build-all:
	$(PYTHON) tools/build.py all

# Build first so a fresh checkout can enter the graphical UEFI menu in one step.
# QEMU inherits the terminal for serial input; closing its window ends this target.
run: build
	@mkdir -p "$(QEMU_TMPDIR)"
	TMPDIR="$(QEMU_TMPDIR)" $(PYTHON) tools/qemu.py "$(ARCH)" --interactive --display "$(QEMU_DISPLAY)" --cpus "$(CPUS)"

test:
	$(PYTHON) tools/test.py

test-fs:
	$(PYTHON) tools/test_filesystems.py

test-repro:
	$(PYTHON) tools/test_reproducible_images.py "$(ARCH)"

check: build
	@mkdir -p "$(QEMU_TMPDIR)"
	TMPDIR="$(QEMU_TMPDIR)" $(PYTHON) tools/qemu.py "$(ARCH)" --screenshots --exercise-menu --cpus "$(CPUS)"

help:
	@echo 'make run                    Build and open the x86-64 UEFI menu (GTK)'
	@echo 'make run ARCH=aarch64       Select aarch64, riscv64 or loongarch64'
	@echo 'make run QEMU_DISPLAY=sdl   Select another QEMU display backend'
	@echo 'make build                 Build ARCH (default: x86_64)'
	@echo 'make build-all             Build all four architectures'
	@echo 'make test                  Run host contract tests'
	@echo 'make test-fs               Test all six disk filesystem formats'
	@echo 'make test-repro [ARCH=all] Compare hashes of two clean image builds'
	@echo 'make check [ARCH=all]       Build and verify UEFI, kernel and screenshots'
	@echo 'Variables: PYTHON=python3 ARCH=x86_64 CPUS=2 QEMU_DISPLAY=gtk'
	@echo 'QEMU_TMPDIR defaults to /tmp for GUI and QMP temporary files'
