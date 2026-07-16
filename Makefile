.PHONY: build app run stop clean

build:
	swift build -c release

app: build
	@bash Scripts/bundle.sh

run: stop app
	@open build/TouchStats.app
	@echo "TouchStats is running — look next to the esc key."

stop:
	@pkill -x TouchStats || true

clean:
	rm -rf .build build
