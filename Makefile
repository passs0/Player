.PHONY: all build run dmg clean

all: build

build:
	@chmod +x build_app.sh
	@./build_app.sh

dmg: build
	@chmod +x scripts/package_dmg.sh
	@./scripts/package_dmg.sh

run: build
	@echo "Launching Player.app..."
	@open build/Player.app 2>/dev/null || ./build/Player.app/Contents/MacOS/Player

clean:
	@rm -rf build *.dmg
