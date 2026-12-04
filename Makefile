VERSION ?= 0.1.2
SDK := $(shell scripts/sdk.sh)
# Command Line Tools keep the swift-testing macro plugin in a subfolder the driver doesn't search.
TESTING_PLUGIN := $(wildcard $(shell xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib)
# Command Line Tools ship the swift-testing framework and its interop dylib outside the default paths.
TESTING_FRAMEWORKS := $(wildcard $(shell xcode-select -p)/Library/Developer/Frameworks)
TEST_FLAGS := $(if $(TESTING_PLUGIN),-Xswiftc -load-plugin-library -Xswiftc $(TESTING_PLUGIN),)
TESTING_RUNTIME := $(wildcard $(shell xcode-select -p)/Library/Developer/usr/lib)
TEST_FLAGS += $(if $(TESTING_FRAMEWORKS),-Xswiftc -F -Xswiftc $(TESTING_FRAMEWORKS) -Xlinker -F -Xlinker $(TESTING_FRAMEWORKS) -Xlinker -rpath -Xlinker $(TESTING_FRAMEWORKS),)
TEST_FLAGS += $(if $(TESTING_RUNTIME),-Xlinker -rpath -Xlinker $(TESTING_RUNTIME),)

.PHONY: all deps gifski build cli app dmg test run clean

all: app

deps: Vendor/lib/libgifski.a Vendor/lib/libvpx.a

gifski: Vendor/lib/libgifski.a

Vendor/lib/libgifski.a:
	scripts/build-gifski.sh

Vendor/lib/libvpx.a:
	scripts/build-libvpx.sh

build cli: Vendor/lib/libgifski.a Vendor/lib/libvpx.a
	SDKROOT=$(SDK) swift build --product giftrim-cli

app: Vendor/lib/libgifski.a Vendor/lib/libvpx.a
	scripts/build-app.sh $(VERSION)

dmg: app
	scripts/make-dmg.sh $(VERSION)

test: Vendor/lib/libgifski.a Vendor/lib/libvpx.a
	SDKROOT=$(SDK) swift test $(TEST_FLAGS)

run: app
	open build/GifTrim.app

clean:
	rm -rf .build build
