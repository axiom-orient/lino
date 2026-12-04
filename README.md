# Lino

iOS 17 이상과 macOS 14 이상에서 **Apple 온디바이스 모델과 외부 AI 서비스를 직접 호출하는 독립 Swift 패키지**입니다. 기본 자동 경로는 API 키나 로그인을 요구하지 않습니다. ChatGPT 플랜, 사용자 키를 쓰는 OpenRouter, 자체 HTTPS 서버도 별도로 호출할 수 있습니다.

## 키·로그인 없는 자동 대화

```swift
import Lino

let conversation = AIConversation()
let first = try await conversation.send("내 여행지는 제주도야. 기억해 줘.")
let next = try await conversation.send("내 여행지는 어디지?")
```

앱이 `conversation`을 재사용하면 사용자가 제공자를 고르거나 키를 넣을 필요 없이 대화를 이어갑니다. 번들 기본 순서는 **Apple 온디바이스 → Kilo 익명 무료 모델 → OVHcloud 익명 API**입니다.

- Apple은 iOS 26 또는 macOS 26 이상, Apple Intelligence 지원·활성화·모델 준비 상태가 필요합니다. 지원하지 않는 OS나 기기는 다음 경로로 이동합니다.
- Kilo는 인증 없이 공개 카탈로그를 조회하고 입력·출력 가격이 0인 `:free` 모델만 선택합니다. NVIDIA 시험 모델은 자동 선택에서 제외합니다.
- OVHcloud는 `gemma-4-26b-a4b`를 인증 없이 호출합니다. 익명 호출의 한도는 서버 응답에 따릅니다.

온디바이스 경로를 사용할 수 없으면 질문과 기존 대화 기록이 외부 제공자로 전송됩니다. 앱의 데이터 전송 안내에는 이 동작을 반영해야 합니다. 자동 경로는 Authorization 헤더·공유 키·사용자 계정·Keychain을 사용하지 않습니다. 기존 ChatGPT 구독이나 OpenRouter 유료 경로로 자동 전환하지 않습니다.

가용성·문맥 한도·네트워크·HTTP 오류가 발생하면 같은 질문과 전체 확정 대화 기록으로 다음 경로를 시도합니다. `Retry-After`와 공급자별 재시도 대기 상태를 지키며, 대기 중인 경로는 건너뜁니다. 각 경로는 요청당 한 번만 시도합니다. 취소와 안전 거절은 즉시 반환합니다.

완료된 답변만 대화 기록에 저장합니다. 미완료 답변은 버리고 다음 경로에서 다시 생성합니다. 모든 경로가 불가하면 `AutomaticAIError.exhausted`에 실패 이유·재시도 가능 시각·오류 코드·요청 ID를 담아 반환하고 기록은 보존합니다. 익명 서비스의 지속 가용성이나 무제한 사용을 보장하지 않습니다.

`reply.provider`와 `reply.previousFailures`로 실제 제공자와 전환 이유를 확인할 수 있습니다. 대기 상태는 `Lino` 인스턴스가, 확정 대화 기록은 `AIConversation`이 소유합니다. 같은 대화의 동시 요청·실행 중 초기화는 `conversationBusy`로 거부합니다. `await conversation.messages`로 기록을 읽고, `try await conversation.reset()`으로 새 대화를 시작합니다.

단발 호출과 Apple 전용 호출도 가능합니다.

```swift
let client = Lino()
let answer = try await client.respond("한 줄로 요약해 줘.")
let availability = client.appleAvailability
let local = try await client.appleOnDevice("기기에서만 처리해 줘.")
```

[Apple Foundation Models](https://developer.apple.com/documentation/foundationmodels) · [Kilo 익명 인증](https://kilo.ai/docs/gateway/authentication#anonymous-access) · [Kilo 무료 모델](https://kilo.ai/docs/gateway/models-and-providers) · [OVHcloud 익명 한도](https://docs.ovhcloud.com/it/guides/public-cloud/ai-machine-learning/ai-endpoints-getting-started)

## 외부에서 경로 목록 갱신

앱을 재배포하지 않고 **제공자 추가·제거, 순서, 활성 여부, 모델, 전체 요청 주소, 모델 카탈로그, 타임아웃과 한도 대기 정책**을 바꿀 수 있습니다. 앱이 관리하는 `Lino`를 대화에 전달합니다.

```swift
let client = Lino()
let conversation = AIConversation(client: client)
```

설정 형식은 [anonymous-routing-v1.json](Configuration/anonymous-routing-v1.json)입니다. 파일 전체를 Firebase Remote Config의 `lino_routing_v1` 값이나 앱 운영자가 관리하는 HTTPS JSON에 넣습니다. 현재 예시의 OVHcloud는 앞선 실제 한도 오류 때문에 비활성화했습니다.

GitHub의 [awesome-free-ai-apis](https://github.com/IdoY12/awesome-free-ai-apis)는 후보 수집에 사용할 수 있습니다. 이 목록은 무키 API와 키가 필요한 무료 티어를 함께 다룹니다. 운영자가 공식 사용 조건과 익명 호출을 확인한 OpenAI 호환 Chat Completions 경로만 설정 JSON에 게시합니다. Lino는 README를 실행하거나 거기서 임의의 주소·키를 추출하지 않습니다.

### HTTPS JSON

```swift
guard let configURL = URL(string: "https://YOUR_CONFIG_HOST/lino-routing.json") else {
    throw MobileAIError.invalidConfiguration
}
try await client.setRoutingConfigurationSource(.https(configURL), refreshInterval: 300)
let reply = try await conversation.send("이어서 이야기해 줘.")
```

처음 연결할 때는 설정 활성화까지 기다립니다. 이후 300초가 지난 첫 요청은 마지막 정상 설정으로 바로 처리하면서 설정을 갱신합니다. 새 설정은 수신·검증이 끝난 뒤 다음 요청부터 사용합니다. `refreshInterval: 0`은 요청마다 갱신을 시작하되 진행 중인 수신을 중복 실행하지 않습니다. 별도 주기 폴링은 하지 않습니다.

`try await client.refreshRoutingConfiguration()`은 갱신 완료까지 기다리며, 이미 갱신 중이면 `refreshInProgress`를 반환합니다. 명시적 갱신 작업의 취소와 소스 교체·해제는 진행 중인 수신도 취소합니다.

### Firebase Remote Config

Firebase SDK·프로젝트·fetch/activate 수명은 소비 앱이 소유합니다. Lino에는 Firebase 의존성이 없습니다. 다음 연결은 이미 Firebase가 설정된 앱에서 사용합니다.

```swift
import FirebaseRemoteConfig

let cached = RemoteConfig.remoteConfig()["lino_routing_v1"].dataValue
if !cached.isEmpty {
    do { try await client.updateRoutingConfiguration(cached) }
    catch { print("Cached routing configuration rejected: \(error.localizedDescription)") }
}

try await client.setRoutingConfigurationSource(.loader { @MainActor in
    let remoteConfig = RemoteConfig.remoteConfig()
    _ = try await remoteConfig.fetchAndActivate()
    return remoteConfig["lino_routing_v1"].dataValue
}, refreshInterval: 43_200)
```

실시간 갱신은 앱이 listener 등록을 보관하고 해제합니다. 새 값은 `activate()` 후 전달합니다.

```swift
let registration = RemoteConfig.remoteConfig().addOnConfigUpdateListener { update, error in
    if let error {
        print("Routing configuration listener failed: \(error.localizedDescription)")
        return
    }
    guard update?.updatedKeys.contains("lino_routing_v1") == true else { return }
    Task { @MainActor in
        do {
            _ = try await RemoteConfig.remoteConfig().activate()
            let data = RemoteConfig.remoteConfig()["lino_routing_v1"].dataValue
            try await client.updateRoutingConfiguration(data)
        } catch {
            print("Routing configuration activation failed: \(error.localizedDescription)")
        }
    }
}
```

Firebase의 실시간 업데이트는 SDK가 새 값을 가져온 뒤 앱에서 활성화하는 방식입니다. Firebase의 기본 운영 fetch 간격은 12시간이므로, 실시간 listener로 변경을 받는 방식과 구분합니다. [Firebase 공식 문서](https://firebase.google.com/docs/remote-config/ios/get-started)

### 설정 계약과 장애 처리

- `version`은 현재 `1`, `revision`은 1 이상 정수입니다. 게시할 때마다 `revision`을 증가시킵니다. 낮은 revision과 같은 revision의 다른 내용은 거부합니다. 되돌릴 때도 내용을 복구한 뒤 새 revision으로 게시합니다.
- `appleOnDevice`로 자동 대화의 로컬 경로를 켜거나 끕니다. `routes` 배열 순서가 외부 경로 우선순위이며 `enabled: false`는 경로를 중지합니다. 모두 끄면 요청을 보내지 않고 `exhausted`를 반환합니다.
- 각 경로에는 고유한 `id`, HTTPS `endpoint`, 그리고 `model` 또는 `modelsURL` 중 하나가 필요합니다. `model`은 운영자가 확인한 익명 모델, `modelsURL`은 가격이 0인 `:free` 모델만 고르는 OpenAI 형식 카탈로그입니다.
- `preferredModelPrefixes`는 카탈로그 선택 순서, `excludedModelPrefixes`는 제외 조건입니다. NVIDIA 시험 모델 제외는 유지합니다. `timeoutSeconds`는 기본 20초·허용 1–60초, `rateLimitCooldownSeconds`는 기본 60초·허용 1–86,400초입니다. 서버의 `Retry-After`가 있으면 우선 적용합니다.
- `rateLimitScope`는 기본 `provider`이며 같은 호스트의 경로들이 한도 대기를 공유합니다. 알려진 Kilo 주소 별칭도 대기를 공유합니다. 모델별 한도가 공식적으로 구분된 고정 모델 경로는 `model`을 사용합니다. 경로 이름이나 순서만 바꿔도 기존 대기는 지워지지 않습니다.
- 설정은 최대 64KiB·경로 32개입니다. URL에 사용자 자격·query·fragment를 넣지 않으며 인증 헤더나 키를 설정으로 전달하지 않습니다. v1의 요청 형식은 OpenAI 호환 Chat Completions입니다.

새 설정은 검증 후 한 번에 활성화합니다. 진행 중인 대화 기록은 유지하고, 이미 시작된 추론 요청은 시작 당시 설정으로 끝냅니다. 갱신 중인 이전 설정 수신이 늦게 끝나도 더 최신 설정을 덮어쓰지 않습니다. 같은 시점의 요청들이 설정 fetch를 중복 실행하지 않습니다.

설정 수신·검증 실패 시 마지막 정상 설정을 유지하며, 초기 정상 설정이 없으면 번들 경로를 유지합니다. 실패는 `await client.routingConfigurationStatus()`와 이후 응답의 `routingConfigurationError`에 남깁니다. 실제 사용한 설정은 `reply.routingRevision`, 경로는 `reply.routeID`로 확인합니다. 새 제공자는 `provider == .configured`로 표시됩니다.

자동 HTTPS 설정 갱신은 설정 서버의 `Retry-After`도 지킵니다. 대화 요청은 설정 갱신을 기다리지 않습니다. 갱신 실패는 다음 자동 시도까지 최소 30초 대기합니다.

정상 설정과 한도 대기는 해당 `Lino` 인스턴스의 메모리에 보존합니다. 앱 재시작용 영속 캐시는 Firebase SDK 또는 소비 앱이 소유합니다. `await client.clearRoutingConfigurationSource()`는 자동 수신만 중단하고 활성 설정을 유지합니다.

## 명시적 서비스 연결

앱의 SwiftPM 의존성에 이 저장소의 Lino 제품을 추가합니다. 앱을 조립할 때 계정 슬롯당 ChatGPTPlanAccount 하나를 만들어 재사용합니다.

```swift
import Lino

let router = Lino()
let account = ChatGPTPlanAccount(appName: "My App", keychainService: "com.example.myapp")

try await account.signIn(openAuthorization: presentSignIn)
let answer = try await router.chatGPTPlan("한 줄로 요약해 줘.", account: account)
```

ChatGPT 플랜 경로는 사용자 동의를 받은 공식 Responses API를 호출하며 토큰을 앱 Keychain에 보관합니다. 이후에는 저장한 계정으로 요청하고, 연결을 끊을 때 `signOut()`을 호출합니다. [ChatGPT 플랜 연결](https://developers.openai.com/siwc/token-sharing-open-source)

`presentSignIn`은 앱이 제공하는 MainActor 함수로, 시스템 브라우저에 인증 URL을 열고 반환합니다. 패키지는 `127.0.0.1`의 임시 포트에서 콜백을 받습니다. 앱은 브라우저 사용 중 콜백을 받을 수 있게 유지하고, 사용자가 브라우저를 닫으면 해당 로그인 `Task`의 `cancel()`을 호출합니다. iOS 브라우저 왕복은 소비 앱에서 실기기로 확인해야 합니다.

OpenRouter 로그인은 일회용 코드를 사용자 소유 키로 교환하고 메모리에서 사용합니다. 키의 승인 화면 기본값은 1시간·0.01달러이며 사용자가 바꿀 수 있습니다. 무료 요청은 `openrouter/free`로 보냅니다. 성공 콜백의 state를 검사하고, state 없이 오는 거절은 세션별 임의 콜백 경로에서만 받아 즉시 `accessDenied`를 반환합니다. [OpenRouter 인증 계약](https://openrouter.ai/docs/guides/overview/auth/oauth)

```swift
let access = try await router.connectOpenRouter(openAuthorization: presentSignIn)
let answer = try await router.openRouterFree("한 줄로 요약해 줘.", access: access)
```

직접 발급한 키도 사용할 수 있습니다.

```swift
let answer = try await router.openRouterFree("한 줄로 요약해 줘.", apiKey: userOpenRouterKey)
let paid = try await router.openRouter("문장을 다듬어 줘.", model: selectedModel, apiKey: userOpenRouterKey)
```

OpenAI 호환 Chat Completions API가 있는 서버에는 완전한 HTTPS 요청 주소를 전달합니다. 인증이 필요한 경우 앱이 그 서버의 사용자 자격을 주입합니다.

```swift
let reply = try await router.chatCompletions(
    "내 요청을 처리해 줘.", endpoint: agentCompletionsURL, model: selectedModel,
    bearerToken: agentSessionToken
)
```

명시적 서비스 호출의 원격 HTTP·구조화 오류는 `AIServiceError`로 반환합니다. `reason`은 기존 `MobileAIError` 분류이며, 실제 HTTP 상태·오류 코드·parameter·메시지·요청 ID·응답 ID·Content-Type·`Retry-After` 시각과 본문 앞부분(최대 64KiB)을 함께 보존합니다. 기존에 `MobileAIError.rateLimited`를 직접 잡던 앱은 `catch let failure as AIServiceError`에서 `failure.reason`을 확인합니다. 입력 검증과 불완전 응답 등의 로컬 오류는 계속 `MobileAIError`를 사용합니다.

ChatGPT 스트림의 중첩 `response.error`도 같은 방식으로 반환합니다. 한도 코드만으로 재시도 시각을 추측하지 않습니다. 토큰 갱신이 확정된 종료 코드를 반환하면 토큰만 지우고 등록 client ID와 host ID는 보존합니다. 일시 장애와 `invalid_client`에서는 토큰을 유지합니다. [OpenAI 오류·복구 계약](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery)

## 검증

```sh
swift test
```

기본 테스트는 실제 로컬 콜백의 성공·거절·취소, OAuth 서명·등록 검증, 합성 HTTP·SSE의 완료·오류 진단을 확인합니다. 토큰 갱신·회전·종료·로그아웃 회귀는 메모리 시험 저장소를 사용합니다. 자동 경로의 한도 초과·대기·복구·대화 기록·취소·거절·유료 모델 제외를 검사합니다.

외부 설정은 HTTPS 수신·주기 갱신·즉시 교체·잘못된 문서·이전 revision 거부·오류 노출·늦은 응답·동시 갱신·취소·경로 중지·카탈로그 교체·한도 대기 보존을 검사합니다. 실제 Firebase 프로젝트의 fetch·activate·실시간 이벤트 검증은 소비 앱 연결에서 별도로 수행합니다.

`LINO_LIVE_ROUTING_CONFIG=1 swift test`는 예시 JSON을 입력으로 적용하고 그 안의 카탈로그·엔드포인트로 실제 익명 응답을 확인합니다. 이 검사는 로컬 파일을 loader에 전달하므로 운영 HTTPS JSON 배포나 Firebase 서버 연결의 증거와 구분합니다.

실제 Apple 모델과 익명 서비스의 응답·대화 기록 재생 검사는 별도로 실행합니다. API 키·로그인·서명된 샘플 앱은 필요하지 않습니다.

```sh
LINO_LIVE_APPLE=1 LINO_LIVE_KILO=1 swift test
```

OVHcloud는 `LINO_LIVE_OVH=1 swift test`로 독립 검사합니다. 실제 429를 받은 경우 서버의 재시도 가능 시각 전에는 다시 실행하지 않습니다.

ChatGPT 실계정 로그인·운영 Keychain 저장·구독 사용량 반영은 이 익명 경로 검사에 포함하지 않습니다.
