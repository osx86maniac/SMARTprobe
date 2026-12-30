CFLAGS = -fobjc-arc -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0
UNIVERSAL = -arch arm64 -arch x86_64

smartprobe: main.m bot.m bot.h
	xcrun clang $(CFLAGS) $(UNIVERSAL) -O2 main.m bot.m -framework Foundation -framework IOKit -framework IOUSBHost -o $@

test: tests.m bot.m bot.h
	xcrun clang $(CFLAGS) -g -fsanitize=address,undefined tests.m bot.m -framework Foundation -framework IOKit -o build-tests
	./build-tests

dist: smartprobe
	rm -rf dist && mkdir dist
	strip -x -o dist/smartprobe smartprobe
	codesign --force --sign - dist/smartprobe
	cp README.md dist/
	cd dist && zip -X smartprobe-macos.zip smartprobe README.md && shasum -a 256 smartprobe-macos.zip > smartprobe-macos.zip.sha256

clean:
	rm -rf dist smartprobe build-tests build-tests.dSYM

.PHONY: test dist clean
