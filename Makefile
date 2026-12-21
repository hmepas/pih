PREFIX ?= $(HOME)

pih: pih.swift
	swiftc -O $< -o $@

.PHONY: install
install: pih
	install -d "$(PREFIX)/bin"
	install -m 755 pih "$(PREFIX)/bin/pih"
