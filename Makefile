.PHONY: build app run stop clean

build:
	swift build -c release

app: build
	@bash Scripts/bundle.sh

run: stop app
	@open build/TouchStats.app
	@echo "TouchStats is running — tap the CPU glyph in the Control Strip (next to esc if TOUCHSTATS_CONTROLSTRIP=0)."

stop:
	@pkill -x TouchStats || true

clean:
	rm -rf .build build
