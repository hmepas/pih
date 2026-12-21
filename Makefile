PREFIX ?= $(HOME)

pih: pih.swift
	swiftc -O $< -lz -o $@

.PHONY: install uninstall clean
install: pih
	install -d "$(PREFIX)/bin"
	install -m 755 pih "$(PREFIX)/bin/pih"

uninstall:
	rm -f "$(PREFIX)/bin/pih"

clean:
	rm -f pih
