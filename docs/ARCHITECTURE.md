# Lino 구조와 확장 기준

## Runo·Folio와 함께 사용하기

Lino는 SwiftPM 외부 의존성 없이 간편 요청과 Vision 인식을 제공한다. 앱이 MLX 모델의 설치·실행·해제나 Agent 승인·복구를 필요로 하면 Runo의 해당 제품을 직접 추가한다. Lino가 Runo 또는 Folio를 불러오지 않는다.

- Runo가 관리하는 한 대화에는 별도 `AIConversation`을 만들지 않는다. 앱이 선택한 인식 결과나 메모를 기존 요청에 전달한다.
- Runo의 `LinoProvider`는 서버 연결용이다. 독립 Lino의 Vision 기능은 앱이 `Lino`를 추가해 호출한다.
- Folio의 개인 자료를 Apple 기기 내에서만 처리하려면 `appleOnDevice(_:history:)` 또는 `AIConversation(destination: .appleOnDevice)`를 사용한다. 기본 자동 경로는 설정에 따라 외부로 전송할 수 있다. Folio 접근과 동기화는 앱이 관리한다.
- Agent가 직접 자료를 검색하고 근거를 읽어야 한다면 앱에서 Runo의 선택 패키지 `FolioAgentTools`를 연결한다. [FolioCore 0.8.0](https://github.com/axiom-orient/Folio/blob/v0.8.0/Package.swift)의 하한인 macOS 27과 iOS 17은 이 조합에만 적용한다. Lino 단독 사용 시에는 Folio가 필요 없다.

[사용법과 버전 표](../README.md) · [경로 설정](../Configuration/README.md) · [패키지 선언](../Package.swift)

## 의존 방향

SwiftPM 제품은 `Lino` 하나입니다. `Lino` 타깃이 `LinoCore`를 의존합니다. 코어에는 다른 패키지 타깃 의존성이 없습니다. 이 방향은 매니페스트가 정합니다. `Lino` 내부의 폴더는 같은 모듈에서 책임을 나누며 별도 컴파일 경계를 만들지는 않습니다.

- [LinoCore](../Sources/LinoCore)는 대화 메시지, 기록 입력 규칙, 불변 응답과 오류 값을 정의합니다. 제공자 이름과 비용 필드는 기존 응답 계약에 포함됩니다. 실행 상태, 요청 주소, 인증, 네트워크, 저장소, Apple SDK 호출은 두지 않습니다.
- [Contracts.swift](../Sources/Lino/Contracts.swift)는 기존 공개 이름을 타입 별칭으로 제공합니다. 소비 앱은 `import Lino`를 유지합니다. 타입 정의의 소속 모듈은 바뀌므로 런타임에 반사된 전체 타입 이름을 저장 키로 쓰지 않습니다. 기존 바이너리와의 호환은 보장하지 않습니다.
- [Lino.swift](../Sources/Lino/Lino.swift)는 클라이언트를 조립하고 입력을 한 번 구성해 호출 경로를 선택합니다. 외부 서비스용 공개 메서드는 각 제공자 파일의 `extension Lino`에 있습니다.

## 한 요청의 흐름

화살표는 호출 방향입니다. 아래 세 경로는 독립적으로 사용할 수 있습니다.

~~~text
AIConversation.send → Lino.respond → 자동 또는 고정 경로 → AutomaticAIRouter
                                  └ 기기 전용 → AppleOnDevice

Lino.chatGPTPlan → ChatGPTPlanAccount → ChatGPTPlan → ResponseStream
Lino.openRouter / Lino.chatCompletions → ChatCompletions

LinoVision → ImageRequestHandler → 앱이 선택한 Vision 요청
~~~

| 책임 | 상태를 소유하는 곳 | 경계 |
|---|---|---|
| 대화 한 개 | [AIConversation](../Sources/Lino/AIConversation.swift) | 목적지는 생성 시 고정합니다. 한 요청만 진행하고, 완료 후 취소 여부를 확인한 뒤 질문과 답변을 함께 추가합니다. |
| 활성 설정과 대기 | [AutomaticAIRouter](../Sources/Lino/Routing/AutomaticAIRouter.swift) | 일반 실패는 해당 경로에서만 대기합니다. 사용량 제한과 서버가 명시한 대기 시간은 같은 할당 범위에서 공유합니다. [후보 선택](../Sources/Lino/Routing/Route.swift)은 값만 사용합니다. |
| 외부 설정 수신 | [ConfigurationSource](../Sources/Lino/Routing/ConfigurationSource.swift) | HTTPS 또는 앱 로더에서 데이터를 읽습니다. 수신 작업 ID와 문서 revision은 각각 다른 목적입니다. 이전 작업은 새 작업을 끝내거나 설정을 덮어쓸 수 없습니다. |
| 익명 호출 | [AnonymousCloud](../Sources/Lino/Providers/AnonymousCloud.swift) | 경로별 카탈로그 선택을 보관합니다. 늦은 실패는 같은 선택에만 적용합니다. 계정과 대화 기록은 보관하지 않습니다. |
| Apple 모델 | [AppleOnDevice](../Sources/Lino/Apple/AppleOnDevice.swift) | 요청마다 확정 기록으로 세션을 구성합니다. 문맥 계산에는 새 질문까지 넣고 생성 호출에서는 새 질문을 한 번만 전달합니다. |
| 이미지 | [LinoVision](../Sources/Lino/Apple/LinoVision.swift) | 한 이미지나 프레임에 대한 요청과 결과만 처리합니다. 인식 결과를 대화로 전달할지는 앱이 결정합니다. |
| ChatGPT 계정 | [ChatGPTPlanAccount](../Sources/Lino/Providers/ChatGPT/ChatGPTPlanAccount.swift) | 계정 슬롯별 인증·응답·로그아웃을 조정합니다. 로그아웃으로 취소된 답변은 후속 작업을 종료할 수 없습니다. [Keychain](../Sources/Lino/Providers/ChatGPT/PlanCredentialStore.swift)은 자격 정보만 저장합니다. |
| 명시적 외부 호출 | [OpenRouter](../Sources/Lino/Providers/OpenRouter/OpenRouter.swift) · [Chat Completions](../Sources/Lino/Providers/ChatCompletions.swift) · [ChatGPT](../Sources/Lino/Providers/ChatGPT/ChatGPTPlan.swift) | 호출별 주소, 자격, 전송 형식과 결과를 처리합니다. 자동 경로 후보에 사용자 계정을 넣지 않습니다. |

[공통 인증](../Sources/Lino/Authorization)은 난수, PKCE, 루프백 콜백을 맡습니다. ChatGPT의 [등록·콜백 규칙](../Sources/Lino/Providers/ChatGPT/PlanAuthorization.swift)과 [신원 확인](../Sources/Lino/Providers/ChatGPT/OpenIDMetadata.swift)은 해당 제공자가 담당합니다. OpenRouter가 허용하는 상태값 없는 거절은 해당 요청의 임의 경로에서만 받습니다. 브라우저 콜백 수신은 로그인 완료를 보장하지 않습니다.

[HTTP 전송](../Sources/Lino/Transport/ProviderHTTP.swift)은 공통 세션 설정, HTTPS 주소 규칙, 인증 헤더와 재시도 시각 해석을 맡습니다. [서비스 오류](../Sources/Lino/Transport/AIServiceError.swift)는 응답의 오류 코드와 진단 정보를 추출합니다. 개별 서비스의 진단 메시지를 다른 대화의 대기 상태에 기록하지 않습니다.

## 확장과 제거

1. 익명 Chat Completions 호환 서비스라면 [설정 v1](../Configuration/README.md)에서 경로를 추가하거나 중지합니다. 주소만 달라지는 제공자에는 `.configured`와 기존 `routeID`를 사용합니다.
2. 인증 방식이나 요청 형식이 다르면 제공자 전용 파일에서 공개 호출과 응답 해석을 구현합니다. 여러 호출에서 공통으로 필요한 값만 코어에 둡니다. 서비스별 토큰이나 요청 본문을 코어 메시지에 추가하지 않습니다.
3. OS 기능은 실제 API를 부르는 지점에서 `@available` 또는 `#available`로 제한합니다. 빌드 SDK에 따라 심벌이 달라지면 모듈 버전도 구분합니다. 표시용 지원 표는 [README](../README.md)에만 관리합니다.
4. 설정 수신 중단, 경로 비활성화, 계정 로그아웃, 대화 초기화는 서로 다른 동작입니다. 하나를 이유로 다른 상태를 자동 삭제하지 않습니다.

## 실행 범위

[기본 테스트](../Tests/LinoTests)는 `swift test`로 실행합니다. 로컬 콜백, 합성 HTTP와 스트림, 메모리 자격 저장소, 경로·기록·취소 조건을 다룹니다. 실제 계정, 운영 Keychain, 기기별 모델과 Vision 실행은 별도의 확인이 필요합니다.

| 선택 실행 옵션 | 외부 효과 |
|---|---|
| `LINO_LIVE_APPLE=1` | 실제 Apple 모델로 대화를 생성합니다. |
| `LINO_LIVE_KILO=1` 또는 `LINO_LIVE_OVH=1` | 해당 서비스로 예제 대화를 전송합니다. |
| `LINO_LIVE_ROUTING_CONFIG=1` | 로컬 예시 설정을 적용하고 활성 외부 경로를 호출합니다. 운영 설정 서버나 Firebase는 사용하지 않습니다. |

실행 옵션은 명령 앞에 붙입니다. 외부 요청은 서버 한도가 적용되므로 허용된 환경에서만 실행합니다. 이 문서는 실행 결과를 기록하지 않습니다.
