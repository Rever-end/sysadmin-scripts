SHELL := /bin/bash
SCRIPTS := bootstrap.sh install.sh $(wildcard lib/*.sh fail2ban/*.sh nginx/*.sh wireguard/*.sh backup/*.sh) singbox/sbox

.PHONY: help lint fmt check install

help:
	@echo "make lint   - shellcheck (нужен shellcheck)"
	@echo "make fmt    - переформатировать shfmt"
	@echo "make check  - bash -n по всем скриптам"
	@echo "make install - симлинки в /usr/local/sbin из этого дерева"

lint:
	shellcheck -x -S warning $(SCRIPTS)

fmt:
	shfmt -w -i 2 -ci $(SCRIPTS)

check:
	@set -e; for f in $(SCRIPTS); do bash -n "$$f" && echo "ok $$f"; done

install:
	bash install.sh
