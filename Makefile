swiftpm_flags := --only-use-versions-from-resolved-file
release_build := swift build -c release --arch arm64 $(swiftpm_flags)

.PHONY: build test check release

build:
	$(release_build)
	test ! -L dist && test ! -d dist/computer-decisions
	mkdir -p dist
	bin="$$( $(release_build) --show-bin-path )" && install -m 755 "$$bin/computer-decisions" dist/computer-decisions

test:
	swift test $(swiftpm_flags)

check:
	xcrun swift-format lint -s -r Sources Tests/DecisionsTests Package.swift
	swift build $(swiftpm_flags)

release: build
	bash scripts/package-macos.sh
