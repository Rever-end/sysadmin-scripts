SHELL := /bin/bash
SCRIPTS := bootstrap.sh install.sh sysadmin.sh $(wildcard lib/*.sh tools/*.sh fail2ban/*.sh nginx/*.sh wireguard/*.sh backup/*.sh) singbox/sbox

.PHONY: help lint fmt check guard install

help:
	@echo "make lint   - shellcheck (нужен shellcheck)"
	@echo "make fmt    - переформатировать shfmt"
	@echo "make guard  - проверки перед push (синтаксис, IP, секреты)"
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

guard:
	bash tools/guard.sh
