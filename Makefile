APP_BUILD = build/DerivedData/Build/Products/Release/SubKo.app

.PHONY: build test cli app run install spike clean

build:
	swift build

test:
	swift test

# 명령줄 도구: .build/release/subko
cli:
	swift build -c release

# macOS 앱: $(APP_BUILD)
app:
	xcodegen generate
	xcodebuild -project SubKo.xcodeproj -scheme SubKoApp -configuration Release \
		-derivedDataPath build/DerivedData -destination 'platform=macOS,arch=arm64' build | tail -3

run: app
	open $(APP_BUILD)

# ~/Applications에 앱을, ~/Workspace/bin 대신 원하는 곳에 CLI를 복사해 쓴다.
install: app cli
	mkdir -p $(HOME)/Applications
	rm -rf $(HOME)/Applications/SubKo.app
	cp -R $(APP_BUILD) $(HOME)/Applications/SubKo.app
	@echo "앱: $(HOME)/Applications/SubKo.app"
	@echo "CLI: $(CURDIR)/.build/release/subko"

# 품질 스파이크(인식 프리셋 비교). Spike/samples에 샘플이 있어야 한다.
spike: cli
	Spike/run-recognition.sh

clean:
	rm -rf .build build SubKo.xcodeproj
