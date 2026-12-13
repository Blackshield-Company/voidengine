# __TITLE__ on Void Engine (a 3D genre starter: tools/new-game.sh --kind __KIND__).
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

# headless: the AI plays on two seeds and the game checks its invariants
smoke: build
	./$(NAME) --seed 1
	./$(NAME) --seed 2

# one frame rendered by the 3D renderer (PBR, shadows, sky) offscreen to shot.ppm
shot: build
	SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./$(NAME) --seed 1 --shot shot.ppm --size 960x540

run: build
	./$(NAME)

clean:
	rm -f $(NAME) $(NAME).exe *.ppm
