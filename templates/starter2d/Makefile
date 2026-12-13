# __TITLE__ on Void Engine (a 2D genre starter: tools/new-game.sh --kind __KIND__).
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../voidengine
ODIN ?= odin
NAME := __NAME__
FLAGS := -collection:voidengine=$(VOIDENGINE)/src

build:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -debug

release:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -o:speed

check:
	$(ODIN) check . $(FLAGS) -no-entry-point

# headless: the built-in autopilot plays on two seeds and checks the game's invariants
smoke: build
	./$(NAME) --seed 1
	./$(NAME) --seed 2

# one frame rendered offscreen (software renderer)
shot: build
	./$(NAME) --seed 1 --shot shot.bmp

run: build
	./$(NAME)

clean:
	rm -f $(NAME) $(NAME).exe *.bmp
