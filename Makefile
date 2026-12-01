APP := build/MX Gesture.app
SIGN_IDENTITY ?= -

.PHONY: app test

app: build/AppIcon.icns
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp Info.plist "$(APP)/Contents/"
	cp build/AppIcon.icns "$(APP)/Contents/Resources/"
	xcrun clang -fobjc-arc -fmodules -Wall -Wextra -Werror -Os -mmacosx-version-min=13.0 \
		-framework AppKit -framework ApplicationServices -framework IOKit -framework ServiceManagement \
		Sources/main.m Sources/Gesture.c -o "$(APP)/Contents/MacOS/MXGesture"
	codesign --force --sign "$(SIGN_IDENTITY)" --options runtime "$(APP)"

build/AppIcon.icns: Assets/AppIcon.png
	mkdir -p build/AppIcon.iconset
	@for size in 16 32 128 256; do \
		sips -z $$size $$size "$<" --out "build/AppIcon.iconset/icon_$${size}x$${size}.png" >/dev/null && \
		sips -z $$((size * 2)) $$((size * 2)) "$<" --out "build/AppIcon.iconset/icon_$${size}x$${size}@2x.png" >/dev/null || exit 1; \
	done
	cp "$<" build/AppIcon.iconset/icon_512x512.png
	iconutil --convert icns --output "$@" build/AppIcon.iconset

test:
	mkdir -p build
	xcrun clang -Wall -Wextra -Werror -I Sources Sources/Gesture.c Tests/GestureTest.c -o build/gesture-test
	./build/gesture-test
