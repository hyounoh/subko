# SubKo

일본어 영상 → 한국어 자막(SRT) 생성기. macOS 앱(SwiftUI) + CLI. 개인용 도구.

## 명령

- `make test` — 단위·통합 테스트 (`swift test`). 통합 테스트는 실제 ffmpeg를 쓰고, 인식·번역 엔진은 가짜로 대체한다.
- `make cli` — `.build/release/subko`
- `make app` — xcodegen으로 프로젝트를 만든 뒤 `build/DerivedData/Build/Products/Release/SubKo.app` 빌드. `SubKo.xcodeproj`는 생성물이므로 커밋하지 않고, 설정은 `project.yml`에서 바꾼다.

## 구조 규칙

- `SubKoCore`는 외부 패키지에 의존하지 않는다. WhisperKit·Translation을 쓰는 코드는 `SubKoEngines`에 둔다.
- 인식기와 번역기는 `SpeechRecognizer`, `Translator` 프로토콜 뒤에 둔다. 새 엔진은 프로토콜 구현으로 추가한다.
- 화면에 보이는 문구는 평이한 한국어로 쓰고 청크·토큰 같은 기술 용어를 노출하지 않는다.
- 원본 영상을 수정·이동·삭제하는 코드를 넣지 않는다. 자막 본문과 API 키는 로그에 남기지 않는다.

## 바꾸기 전에 알아둘 것

- WhisperKit은 순차 처리(`chunkingStrategy: .none`)로, 프롬프트 없이 쓴다. VAD 병렬 분할과 프롬프트는 타임스탬프를 망가뜨린다(`docs/quality-spike.md`).
- 토크나이저 폴더를 지정하지 않으면 WhisperKit이 `~/Documents/huggingface`를 써서 앱이 문서 폴더 권한을 묻는다. `tokenizerFolder`를 유지할 것.
- SwiftUI 앱은 `application(_:open:)`을 델리게이트로 넘기지 않는다. 파일 열기는 `AppDelegate`의 Apple Event 핸들러가 받는다.
- 가독성 기본값(한 줄 18자, 초당 15자)과 프리셋별 모델은 `docs/decisions.md`에 근거가 있다. 기준을 낮출 때는 그 문서를 함께 고친다.
