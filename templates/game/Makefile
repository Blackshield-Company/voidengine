# __TITLE__ on Void Engine.
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../voidengine
ODIN ?= odin
NAME := __NAME__
VERSION ?= $(shell git describe --tags --always 2>/dev/null || echo dev)
FLAGS := -collection:voidengine=$(VOIDENGINE)/src


build:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -debug

release:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -o:speed

check:
	$(ODIN) check . $(FLAGS) -no-entry-point

smoke: build
	./$(NAME) --smoke 600

run: build
	./$(NAME)

# Linux package: dist/$(NAME)-$(VERSION)-linux-x86_64.tar.gz (engine tools/package.sh)
package:
	sh $(VOIDENGINE)/tools/package.sh --name $(NAME) --version $(VERSION) --engine $(VOIDENGINE) --check

clean:
	rm -rf $(NAME) dist
