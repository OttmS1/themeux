PREFIX  ?= $(HOME)/.local
LIB_DIR := $(PREFIX)/share/themeux
BIN     := $(PREFIX)/bin/themeux

# Code goes to LIB_DIR; user config lives in ~/.config/themeux (see `themeux init`).
# To update: git pull && make install
install:
	rm -rf $(LIB_DIR)
	mkdir -p $(LIB_DIR) $(PREFIX)/bin
	install -m 755 main.sh $(LIB_DIR)/themeux
	install -m 644 generate.py hooks.py $(LIB_DIR)/
	cp -r example $(LIB_DIR)/example
	ln -sfn $(LIB_DIR)/themeux $(BIN)

uninstall:
	rm -rf $(LIB_DIR) $(BIN)

.PHONY: install uninstall
