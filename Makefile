# Shortcuts for tools/haati. This file FORWARDS ONLY —
# every build decision lives in tools/haati so there is one definition of how Haati builds.
#
#   odin run tools/haati -- <command>

ODIN := $(if $(wildcard tools/odin/odin.exe),./tools/odin/odin.exe,$(if $(wildcard tools/odin/odin),./tools/odin/odin,odin))
ifneq ($(wildcard tools/odin/odin.exe)$(wildcard tools/odin/odin),)
export ODIN_ROOT := $(CURDIR)/tools/odin
endif
HAATI := $(ODIN) run tools/haati --

.PHONY: help setup run debug build check overwatch app package test prebuild deps shaders mcp clean distclean

help:      ; @$(HAATI) help
setup:     ; @$(HAATI) setup
run:       ; @$(HAATI) run
debug:     ; @$(HAATI) debug
build:     ; @$(HAATI) build
check:     ; @$(HAATI) check
overwatch: ; @$(HAATI) overwatch
app:       ; @$(HAATI) app
package:   ; @$(HAATI) package
prebuild:  ; @$(HAATI) prebuild
deps:      ; @$(HAATI) deps $(NAME)
shaders:   ; @$(HAATI) shaders
mcp:       ; @$(HAATI) mcp
clean:     ; @$(HAATI) clean
distclean: ; @$(HAATI) clean --all
test:      ; @$(HAATI) test $(if $(NAME),--name=$(NAME),)
