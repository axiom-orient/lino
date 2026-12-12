# Lino

Swift 앱에서 대화를 이어 가거나, 기기에서 이미지를 인식하거나, 지정한 AI 서비스에 요청할 수 있습니다. SwiftPM에서 **`Lino` 제품 하나**를 선택하고 `import Lino`로 시작합니다. 외부 패키지 의존성은 없습니다.

**전송 범위를 먼저 선택하세요.** 기본 `AIConversation()`은 Apple 모델을 사용할 수 없거나 요청을 완료하지 못하면 새 질문과 이전 대화 전체를 외부 서버로 보낼 수 있습니다. 기기 안에서만 처리할 자료에는 `.appleOnDevice`를 지정하세요.

## 지원 버전

| 실행 환경 | 사용할 수 있는 기능 | Apple 모델 토큰 수 |
|---|---|---|
| iOS 17 이상, 26 미만 | 외부 AI, 대화 기록, 경로 설정 | Apple 모델 사용 불가 |
| iOS·macOS 26.0~26.3 | 위 기능과 Vision, Apple 기기 내 텍스트 생성 | `.unavailable` |
| iOS·macOS 26.4 이상 | 생성 전 입력이 문맥 한도에 맞는지 확인 | `.transcript`로 답변까지 포함한 대화 전체를 계산 |
| iOS·macOS 27 이상, FoundationModels 2 SDK로 빌드 | 입력 한도 확인과 응답별 사용량 조회 | `.reported`로 해당 응답의 사용량 제공 |

Mac은 **macOS 26 이상, Apple Silicon 전용**입니다. [매니페스트](Package.swift)는 Swift tools 6.3을 요구합니다. [Xcode 26.4](https://developer.apple.com/documentation/xcode-release-notes/xcode-26_4-release-notes)에 Swift 6.3과 26.4 SDK가 포함됩니다. 26.4 SDK로 빌드한 앱은 OS 27에서도 대화 전체를 계산합니다.

Apple 모델은 지원 기기에서 Apple Intelligence가 켜져 있고 모델이 준비돼야 합니다. `client.appleAvailability`로 현재 상태를 읽습니다. Vision은 이 상태와 독립적으로 사용합니다.

`reply.totalTokens`는 토큰 수를 알 수 있을 때만 숫자를 반환합니다. **대화 전체를 센 값을 턴마다 더하면 이전 내용이 중복됩니다.** `reply.tokenCount`로 출처를 구분하세요. 생성 후 계산만 실패하면 답변을 보존하고 `.countingFailed`를 반환합니다. 외부 서비스가 사용량을 제공하면 `.reported`, 생략하면 `.unavailable`입니다. [Apple의 문맥 한도와 토큰 계산](https://developer.apple.com/videos/play/wwdc2026/241/) · [응답별 사용량](https://developer.apple.com/documentation/foundationmodels/languagemodelsession/response/usage)

## 대화

```swift
import Lino

let client = Lino()
let conversation = AIConversation(client: client, destination: .appleOnDevice)
let first = try await conversation.send("내 여행지는 제주도야.")
let next = try await conversation.send("내 여행지는 어디지?")
```

| 전송 대상 | 동작 |
|---|---|
| `.appleOnDevice` | Apple 모델만 호출합니다. 기기 미지원, 준비 실패, 문맥 초과 시 외부로 넘기지 않습니다. |
| `.route(endpoint)` | 활성 설정에서 해당 `AIEndpoint`와 모든 필드가 일치하는 경로만 사용합니다. 비활성화되거나 변경되면 `AIRoutingConfigurationError.superseded`를 반환합니다. |
| `.automatic` 기본값 | 번들 순서는 Apple → Kilo → OVHcloud입니다. 활성 설정의 순서와 대기 시간을 따릅니다. 계정이나 사용자 키를 쓰는 경로로 자동 전환하지 않습니다. |

고정 경로는 `await client.routingConfiguration()`에서 읽은 항목 중 앱이 허용하고 사용자가 선택한 값을 전달합니다. 카탈로그 경로는 선택 모델이 바뀔 수 있습니다. 모델까지 고정하려면 `model`이 지정된 항목을 사용합니다.

같은 대화에는 같은 `AIConversation`을 보관하세요. 완료한 질문과 답변만 `await conversation.messages`에 추가됩니다. 실행 중 전송이나 초기화는 `conversationBusy`로 거부합니다. `try await conversation.reset()`은 기록만 비웁니다. 다른 전송 대상을 쓰려면 새 대화를 만드세요.

단발 호출에는 `client.respond(_:history:)` 또는 `client.appleOnDevice(_:history:)`를 사용합니다. 자동 경로의 실패, 재시도, 외부 설정 갱신은 [경로 설정 안내](Configuration/README.md)를 참고하세요.

## Vision 인식

한 장의 사진, 스크린샷, 스캔 문서 또는 카메라 프레임을 처리합니다. 이미지와 결과를 대화에 추가하거나 AI 서버에 자동 전송하지 않습니다.

```swift
import Foundation
import Lino
import Vision

@available(iOS 26, macOS 26, *)
func readText(_ data: Data, isDocument: Bool) async throws -> String {
    let image = LinoVision(data)
    return try await image.text(layout: isDocument ? .document : .image)
}
```

`text()`는 일반 사진에서 글자를 줄 단위로 읽습니다. `text(layout: .document)`는 문서 구조를 따라 읽습니다. 두 방식 모두 언어를 자동 감지합니다. 인식한 글자가 없으면 `MobileAIError.noText`, 요청 자체가 실패하면 Vision 오류를 전달합니다.

```swift
if #available(iOS 26, macOS 26, *) {
    let photo = LinoVision(imageData)
    let (labels, codes) = try await photo.recognize(
        ClassifyImageRequest(), DetectBarcodesRequest()
    )
    let names = labels.map(\.identifier)
    let values = codes.compactMap(\.payloadString)
}
```

`recognize`는 [Apple의 이미지 처리 요청](https://developer.apple.com/documentation/vision/imageprocessingrequest)을 조합합니다. 표·문단은 [RecognizeDocumentsRequest](https://developer.apple.com/videos/play/wwdc2025/272/), 위치·신뢰도가 포함된 글자는 [RecognizeTextRequest](https://developer.apple.com/documentation/vision/recognizetextrequest)를 사용하세요. 얼굴 영역, 신체 자세, 전경 분리 등도 해당 기기와 OS가 지원하는 요청을 전달할 수 있습니다. [여러 요청](https://developer.apple.com/videos/play/wwdc2024/10163/)의 결과는 전달한 순서대로 원래 타입을 유지합니다. 함께 요청한 분석 중 하나가 실패하면 오류를 반환합니다.

방향을 지정할 때는 `LinoVision(data, orientation: orientation)`을 사용합니다. `CGImage`, `CIImage`, 로컬 이미지 파일이나 카메라 버퍼에는 `LinoVision(ImageRequestHandler(input))`을 사용합니다. PDF는 필요한 페이지를 앱에서 이미지로 렌더링해 전달합니다. 동영상 전체를 추적하거나 임의 문서 파일을 변환하지 않습니다.

## 계정과 직접 호출

아래 예시는 앱에서 준비한 인증 화면과 자격 정보를 사용합니다. 각 호출은 독립적이며 자동 대화 기록을 읽거나 바꾸지 않습니다.

```swift
let account = ChatGPTPlanAccount(appName: "My App", keychainService: "com.example.myapp")
try await account.signIn(openAuthorization: presentSignIn)
let answer = try await client.chatGPTPlan("한 줄로 요약해 줘.", account: account)
```

- **ChatGPT**는 계정 슬롯마다 `ChatGPTPlanAccount` 한 개를 재사용합니다. `signedInAccount()`로 계정을 확인합니다. `signOut()`은 진행 중인 답변을 취소하고 로컬 토큰을 지운 뒤 서버 철회를 요청합니다. 철회를 확인하지 못하면 `revocationUnconfirmed`를 반환합니다. 등록 정보와 호스트 ID는 보존합니다. [계정 연결](https://developers.openai.com/siwc/token-sharing-open-source) · [오류와 복구](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery)
- **OpenRouter**는 `client.connectOpenRouter(openAuthorization:)`로 받은 `OpenRouterAccess`를 메모리에서 사용합니다. 인증 요청에 1시간과 0.01달러를 기본값으로 전달합니다. 직접 발급한 키도 사용할 수 있습니다. [OpenRouter 인증](https://openrouter.ai/docs/guides/overview/auth/oauth)
- **브라우저 인증**은 앱의 `@MainActor` 함수인 `presentSignIn`이 URL을 엽니다. 로그인 동안 `127.0.0.1` 콜백을 받을 수 있어야 합니다. 사용자가 브라우저를 닫으면 로그인 작업을 취소하세요.

```swift
let access = try await client.connectOpenRouter(openAuthorization: presentSignIn)
let free = try await client.openRouterFree("요약해 줘.", access: access)
let selected = try await client.openRouter("다듬어 줘.", model: modelID, apiKey: userKey)
let custom = try await client.chatCompletions(
    "요약해 줘.", endpoint: endpointURL, model: modelID, bearerToken: serverToken
)
```

직접 호출하는 서버는 전체 HTTPS 주소와 해당 서버용 인증값을 받습니다. 서비스 오류는 `AIServiceError`의 `reason`, 상태 코드, 요청 ID와 `retryAt` 등으로 확인합니다. `bodyPrefix`에는 응답 본문 앞부분이 최대 64 KiB까지 들어갈 수 있습니다. 민감한 원문을 로그에 남기지 마세요.

[내부 구조와 확장 기준](docs/ARCHITECTURE.md) · [경로 설정](Configuration/README.md) · [예시 JSON](Configuration/anonymous-routing-v1.json)
