# Lino 경로 설정

[사용법](../README.md) · [설정 예시](anonymous-routing-v1.json) · [설정 계약](../Sources/Lino/Routing/AIRoutingConfiguration.swift)

자동 경로는 설정을 공유하는 `Lino` 인스턴스 단위로 관리합니다. 서로 다른 계정이나 전송 정책을 분리할 때는 별도의 `Lino()`를 생성합니다. 기존 값을 복사하면 내부 라우터를 공유합니다.

**자동 모드는 질문과 이전 대화를 활성 경로로 보낼 수 있습니다.** 운영자가 관리하는 설정만 연결하고 앱이 수신처와 전송 범위를 안내해야 합니다. 특정 서버만 허용하려면 `.route(endpoint)`를 지정합니다. 기기 전용 대화에서는 원격 경로 설정을 조회하지 않습니다.

## 기본값과 예시의 차이

번들 설정은 revision 0입니다. Apple을 먼저 시도하고 Kilo의 무료 모델 카탈로그, OVHcloud의 고정 모델 순으로 진행합니다. [예시 JSON](anonymous-routing-v1.json)은 revision 1이며 OVHcloud를 비활성화합니다. 앱이 예시를 적용할 때만 이 차이가 반영됩니다. 외부 모델의 지속적인 가용성이나 가격은 보장하지 않습니다.

## 설정을 전달하는 방법

앱이 이미 받은 JSON은 `try await client.updateRoutingConfiguration(data)`로 적용합니다. 갱신 시점까지 SDK가 관리하려면 HTTPS 주소나 로더를 등록합니다.

```swift
import Foundation
import Lino

let client = Lino()
guard let url = URL(string: "https://config.example.org/lino-routing.json") else {
    throw MobileAIError.invalidConfiguration
}
try await client.setRoutingConfigurationSource(.https(url), refreshInterval: 300)
let status = await client.routingConfigurationStatus()
```

처음 등록하면 수신과 활성화가 끝날 때까지 기다립니다. 이후에는 갱신 시각이 지난 뒤 들어온 첫 라우팅 요청이 마지막 정상 설정으로 시작하면서 갱신을 예약합니다. 별도 주기 폴링은 없습니다. `refreshInterval`은 0~86,400초이며 0이면 요청마다 갱신을 시도합니다. 진행 중인 수신은 중복 실행하지 않습니다.

- `refreshRoutingConfiguration()`은 갱신 결과를 기다립니다. 소스가 없으면 `noSource`, 이미 갱신 중이면 `refreshInProgress`를 반환합니다.
- `clearRoutingConfigurationSource()`는 자동 갱신을 중단합니다. 현재 활성 설정은 유지합니다. 외부 호출을 중단하려면 더 높은 revision에서 해당 경로도 비활성화하세요.
- 소스를 교체·해제하거나 유효한 설정을 직접 적용하면 기존 수신을 취소합니다. 늦게 도착한 이전 작업의 결과는 활성화하지 않습니다.
- 수신·해석·적용에 실패하면 기존 설정을 유지합니다. 첫 성공 전에는 번들 설정을 사용합니다. 앱에서 최초 활성화 실패를 허용할 수 없다면 오류를 처리한 뒤 대화를 시작하세요.
- 자동 갱신 실패 후에는 갱신 간격, 최소 30초, 설정 서버가 제공한 `Retry-After` 중 가장 늦은 시각까지 기다립니다. 상태와 대기는 메모리에만 보관합니다.

## JSON v1

| 항목 | 적용 규칙 |
|---|---|
| `version`, `revision` | 버전은 1, 외부 revision은 1 이상입니다. 낮은 값과 같은 번호의 다른 내용은 거부합니다. 이전 내용으로 되돌릴 때도 번호를 올립니다. |
| `appleOnDevice`, `routes` | 자동 모드의 Apple 사용 여부와 외부 경로 순서입니다. 문서는 최대 64 KiB, 경로는 최대 32개입니다. 모두 끄면 `exhausted([])`입니다. |
| `id`, `enabled` | ID는 1~64자의 영문자·숫자·하이픈·마침표·밑줄로 구성합니다. 중복 ID 및 `appleOnDevice`는 허용하지 않습니다. `enabled`를 생략하면 활성입니다. |
| `endpoint` | OpenAI 호환 Chat Completions 요청의 전체 HTTPS 주소입니다. URL에 사용자 정보, 쿼리, 프래그먼트를 넣을 수 없습니다. 키나 인증 헤더를 설정에서 받지 않습니다. |
| `model`, `modelsURL` | 고정 모델명 또는 HTTPS 카탈로그 주소 중 하나를 지정합니다. 고정 모델의 익명 사용 조건은 운영자가 확인합니다. Kilo 고정 모델은 `:free`로 끝나야 합니다. |
| `preferredModelPrefixes`, `excludedModelPrefixes` | 카탈로그 우선순위와 제외 목록입니다. 각 목록 최대 16개, 항목은 1~128자의 공백 없는 출력 가능 ASCII입니다. `nvidia/` 모델은 제외합니다. |
| `timeoutSeconds` | 기본 20초, 허용 범위 1~60초입니다. |
| `rateLimitCooldownSeconds` | 한도 오류에 서버의 `Retry-After`가 없을 때 사용합니다. 기본 60초, 허용 범위 1~86,400초입니다. 번들 Kilo에는 3,600초를 지정합니다. |
| `rateLimitScope` | 기본 `provider`는 호스트와 포트가 같은 경로끼리 대기합니다. Kilo 별칭도 대기를 공유합니다. `model`은 고정 모델 경로에만 허용합니다. |

[카탈로그 선택 코드](../Sources/Lino/Providers/AnonymousCloud.swift)는 `:free` 접미사와 입력·출력 가격 문자열 전체가 0인지 확인합니다. 허용한 목록 중 선호하는 접두사 순서로 고르고 일치하는 항목이 없으면 첫 허용 모델을 고릅니다. 선택한 모델은 같은 경로에서 최대 300초 동안 재사용합니다. [Kilo 인증](https://kilo.ai/docs/gateway/authentication) · [모델 안내](https://kilo.ai/docs/gateway/models-and-providers)

## 전환과 실패

서버가 지정한 `Retry-After`와 사용량 제한은 `rateLimitScope`에 따라 공유합니다. 경로 이름이나 설정 번호를 바꿔도 같은 범위에 남은 대기 시간은 유지됩니다. 일반 네트워크 오류나 잘못된 응답은 실패한 경로만 30초 동안 대기시킵니다. 설정 교체 후에 도착한 이전 경로의 일반 오류는 새 설정에 기록하지 않습니다.

자동 요청은 각 후보를 최대 한 번 시도합니다. 가용성·한도·통신·응답 형식 등 `RouteFailure`로 분류되는 실패에서만 다음 후보로 이동합니다. 취소, 안전 거절, 설정 교체, 분류하지 못한 오류는 즉시 호출자에게 전달합니다. 문맥 초과는 다른 대화의 재시도를 지연시키지 않습니다.

각 후보를 시작하기 전과 카탈로그에서 모델을 선택한 후 전송 직전에 revision을 확인합니다. 이미 전송한 자동 요청의 성공 응답은 시작 당시의 revision을 가집니다. 고정 경로의 성공 응답은 반환 전에도 revision을 대조합니다. 요청 중 revision이 변경되면 `superseded`가 될 수 있습니다. 다음 요청은 현재 설정에서 고정한 항목 전체가 일치해야 합니다. 이미 전송한 요청을 원격에서 취소했다는 뜻은 아닙니다.

`reply.routeID`, `reply.routingRevision`, `reply.previousFailures`는 해당 요청의 결과입니다. 후보가 모두 실패하면 `AutomaticAIError.exhausted`에 실패 목록이 담깁니다. 같은 클라이언트에서 다음 요청이 대기 중인 경로를 건너뛰면 실패 종류와 재시도 시각만 이어받습니다. 원래 요청의 메시지와 ID는 공유하지 않습니다. 설정 오류는 `routingConfigurationStatus().lastError`와 응답의 `routingConfigurationError`로 구분합니다.

## 선택 사항인 Firebase Remote Config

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

앱은 필요할 때 등록을 해제하고 로컬 캐시를 관리합니다. [Firebase Remote Config 안내](https://firebase.google.com/docs/remote-config/ios/get-started)
