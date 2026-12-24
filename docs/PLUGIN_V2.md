# Pinned native plugin v2

이 계약은 격리된 SDK 후보의 오프라인 구현 계약입니다. 배치·실제 FCP/native 수용을 뜻하지 않습니다. v1 table은 바꾸지 않으며 Motion controls와 adapter에는 v1/manual fallback이 없습니다.

public header의 v1 handler params는 nonnull dictionary입니다. 실제 dispatcher가 누락·
비dictionary params를 빈 dictionary로 바꾼 뒤 호출합니다. v2 error domain도 SDK가
보유한 nonnull NSString 상수입니다. 이 명시적 nullability는 ABI/table 배치를 바꾸지 않습니다.
나머지 v1 포인터는 기존의 미지정 계약을 `_Null_unspecified`로 명시하여 유지합니다.
이는 standalone strict consumer를 위한 완전성 표기이며 nullable/nonnull 보장을 새로 부과하지 않습니다.

## 공식 loader 진입

기존 `debug.loadPlugin` route를 다음 exact params로 호출합니다. 두 image 모두 이 route를 사용하며 각 image의 고정 `SpliceKitPlugin_initV2`를 SDK가 호출합니다.

```json
{"method":"debug.loadPlugin","params":{"action":"load","mode":"pinnedV2","path":"/absolute/image.dylib","pluginId":"product.owned.id","dataPath":"/absolute/data"}}
```

load에는 위 다섯 키가 모두 필요하며 추가 키와 잘못된 action/mode 조합은 거부합니다. SDK가 `SpliceKitPluginInstallPinnedV2(path, pluginId, dataPath, &error)`를 호출합니다. imagePath와 dataPath는 절대 경로이며 SDK가 dataPath를 생성하거나 초기화하지 않습니다. 성공 시 기존 JSON-RPC result가 아래 capability/receipt dictionary입니다. 실패 시 result 대신 JSON-RPC error가 있으며 `code=-32000`, `message` 문자열, `data={domain:"SpliceKit.PluginV2",code:<정수>}`입니다. 이 route 선택은 별도 RPC나 client 인증 단계를 추가하지 않습니다.

제품 entry는 public header의 `SpliceKitPluginInitFuncV2` 서명입니다. table 순서는 `abiVersion, structSize, copyCapabilities, registerMainRequestMethod, copyRequestIdentity, enqueueRequestEvent, setConnectionClosedHandler`이며 version은2, size는 SDK header의 sizeof입니다. 제품은 table·문자열·block을 보관할 때 복사하고 owner/context를 strong으로 보관합니다. `copy*`는 immutable NSDictionary의 +1 반환이며 `NS_RETURNS_RETAINED`를 명시합니다. 그 외 반환 객체는 +0입니다.

명시적인 v2 loader 요청은 실제 transport가 legacy fallback·FCP 전처리·plugin context
생성 전에 처리합니다. 성공은 `result`, 실패는 최상위 `error`로 반환하며 `result.error`로
감싸지 않습니다. mode가 없는 v1 load/unload 요청이 loader에서 실패하면 같은 형태의
error dictionary를 `result.error`에 담아 반환합니다. 3.3.9는 문자열 오류를 최상위
`error`로 반환했으므로, 이 경로의 client는 `result.error`도 확인해야 합니다.

### Read-only installed status

이미 설치된 v2 image는 같은 route의 다음 exact 세 키로만 조회합니다.

```json
{"method":"debug.loadPlugin","params":{"action":"status","mode":"pinnedV2","pluginId":"product.owned.id"}}
```

성공 result는 아래 canonical capability/receipt와 **같은 필드·값**이며 status용
필드를 추가하지 않습니다. SDK의 live installed v2 owner·image/provider pin registry만
읽습니다. image를 다시 열거나 install/init·repair·plugin request context·native work를
만들지 않습니다. transport가 이 요청을 legacy FCP 전처리 전에 처리합니다.
missing/v1/failed/in-progress 또는 runtime 종료로 invalidated된 owner는
`error={code:-32000,message:<문자열>,data:{domain:"SpliceKit.PluginV2",code:16}}`입니다.
잘못된 키·mode·pluginId는 같은 error shape의 code1입니다. 미설치를 감지한 뒤
load로 바꾸거나 retry/poll/reinstall하는 동작은 없습니다. C ABI와 table은 그대로입니다.

공동 seal `70728b5e`의 Motion typed bootstrap은 연결·검토된 후보 신원이 이미 준비된
상태에서 고수준 호출 한 번만 허용하며, 첫 RPC 전에 다음 중 하나를 명시적으로 고릅니다.

|선택|순서|최대 RPC|
|---|---|---|
|fresh|controls load → adapter load → existingXMLPreparationRuntime|3|
|existing-pair|controls status → adapter status → 같은 runtime getter|3|

fresh의 status는0회이고 existing-pair의 status는 image별1회입니다. readiness5와
합계8RPC 이하이며 event wait RPC는0회입니다. list/class/marker/version/method-list 등
추가 probe·혼합 모드·실패 후 복구는 허용하지 않습니다. runtime getter는 실제 registry와
공개 clock의 metadata만 결속하며 숨은 socket/RPC·private 전처리·wait·snapshot/context
준비를 하지 않습니다. launcher/startup/stop는 이 예산 밖의 별도 native admission이며
이 계약이 실제 실행을 승인하지 않습니다.

## Canonical dictionary와 오류

설치 receipt 및 설치 후 `copyCapabilities`의 exact 필드는 다음과 같습니다.

|필드|JSON type / 값|
|---|---|
|abiVersion|정수2|
|structSize|정수 sizeof(SpliceKitPluginHostV2)|
|runtimeGeneration|SDK가 process별로 생성한 UUID 문자열|
|ownerId|SDK가 발급한 UUID 문자열|
|imageIdentity|아래 image dictionary|
|providerImageIdentity|아래 SDK provider image dictionary|
|pinPolicy|문자열 `processLifetime`|
|loaderGuardPolicy|문자열 `allSdkLoaderAliases`|
|requestContextVersion|정수2|
|eventDelivery|문자열 `connectionBoundQueue`|
|subscriptionBarrier|문자열 `ackFrameEnqueuedBeforeActivation`|
|disconnectInvalidation|문자열 `beforeCallback`|

image dictionary는 `path` canonical 문자열, `sha256` lowercase64hex 문자열, `device`와 `inode` canonical unsigned decimal 문자열, `uuids` 정렬된 Mach-O LC_UUID 문자열 배열입니다. uint64를 JSON number로 반환하지 않습니다. SDK runtimeGeneration은 제품 launcher generation과 별개입니다. 제품이 자기 receipt에 두 신원을 명시적으로 결속해야 하며 같다고 추측하지 않습니다.

`copyRequestIdentity`의 exact 필드는 `runtimeGeneration, ownerId, connectionId, connectionGeneration, requestId`이며 모두 문자열입니다. UUID 기반 필드는 SDK가 생성하며 `connectionGeneration`은 canonical unsigned decimal 문자열입니다. JSON-RPC id나 fd를 authority로 사용하지 않습니다. close callback identity는 requestId를 제외한 같은 네 필드입니다.

모든 v2 NSError domain은 `SpliceKit.PluginV2`이며 code는 public enum과 일치합니다: 1 invalidArgument, 2 duplicate, 3 busy, 4 imageError, 5 entryError, 6 initError, 7 invalidOwner, 8 invalidContext, 9 connectionClosed, 10 notSubscribed, 11 queueFull, 12 methodConflict, 13 timeout, 14 exception, 15 protected, 16 notInstalled입니다. 성공은 error를 nil로 지우며 실패는 error를 채웁니다. copy/install은 nil, BOOL 함수는 NO를 반환합니다. enqueue는 0 accepted-for-queue, 1 invalidContext/invalid argument/owner/serialization, 2 connectionClosed, 3 notSubscribed, 4 queueFull을 반환하며 NSError가 세부 원인입니다. 불완전한 init 중 copyCapabilities는 nil/notInstalled입니다. init 실패 후 owner/method는 철회되며 해당 image/ID의 재설치는 거부합니다.

## Live context와 main admission

SDK는 완전히 framing된 transport 요청마다 opaque context를 생성하고 v2 main handler에 명시적으로 전달합니다. method 이름은 full name 그대로이며 기존 method를 덮어쓰지 않습니다. 로컬 callMethod·context 없는 async wrapper·params에 넣은 가짜 context는 v2 authority를 만들지 못합니다.

`copyRequestIdentity`는 단순한 저장값 getter가 아닙니다. **새 native 단계마다 호출하여 live owner/context/connection을 검증해야 합니다.** close 또는 main queued timeout 뒤에는 nil을 반환합니다. main admission 이전 timeout은 뒤늦은 handler 실행을 막습니다. 이미 admitted된 native 작업을 물리적으로 중단하지는 않습니다. handler 예외도 context를 철회합니다. 정상 handler/ACK 완료는 retained prepare context의 event authority를 철회하지 않습니다. 이 authority는 owner/connection/subscription이 유효할 때만 event enqueue를 허용하며 새 RPC invocation이나 제품의 terminal lease를 되살리지 않습니다. 제품은 별도 절대 deadline·terminal 상태를 매 단계 검사해야 합니다.

## Writer·ACK·disconnect

wire event는 `{jsonrpc:"2.0",method:"event",params:{type:<eventName>,data:<payload>}}`입니다. Motion은 `fcpAgent.media.existingXMLPreparation.completed` 하나를 사용합니다. SDK는 그 context의 단일 연결에만 enqueue하며 immutable NDJSON bytes를 보관합니다. 성공은 peer 수신·native wait 반환·XML 성공의 증명이 아닙니다.

`events.subscribe`는 기존 patterns exact/wildcard 형식을 유지합니다. result는 `status:"subscribed", patterns:[문자열], connectionId:문자열, connectionGeneration:decimal문자열, subscriptionId:UUID문자열`입니다. ACK frame이 동일 writer queue에 들어간 뒤에만 subscription이 active입니다. prepare ACK와 completion event는 어느 순서로 도착해도 유효하며 특정 순서를 강제하지 않습니다.

`events.unsubscribe`의 result exact key는 `status, connectionId, connectionGeneration`
세 개이며 `status`는 문자열 `unsubscribed`입니다. `connectionId`는 SDK가 발급한
동일 live connection의 비어 있지 않은 opaque 문자열이고, `connectionGeneration`은
canonical unsigned-decimal 문자열(`0` 또는 `[1-9][0-9]*`)입니다.
`patterns`와 `subscriptionId`는 없습니다. 이미 unsubscribe된 연결에서도 같은
connection identity pair를 반환하며 subscribe/unsubscribe가 이 pair를 바꾸지 않습니다.

Motion consumer는 같은 연결의 성공 subscribe ACK에서 보관한 두 문자열과
unsubscribe ACK의 pair가 byte-for-byte 일치해야 합니다. 추가·누락 key, 잘못된
type/status, 비정규 generation과 old/foreign pair를 거부합니다. 비교 전에 숫자로
변환하거나 정규화하지 않으며 필드를 무시하거나 추가 RPC·retry·reconnect·재구독으로
우회하지 않습니다. 기존 bootstrap/readiness/cleanup 예산은 그대로입니다.
이 pair로 owner/request-context/native 권한이나 source 성공을 합성하지 않습니다.

unsubscribe는 subscription을 먼저 철회하고 아직 전송이 시작되지 않은 subscription
frame을 폐기한 뒤 같은 writer에 ACK를 넣습니다. 이미 부분 전송된 frame은 ACK보다
먼저 완료될 수 있지만 ACK 뒤로 넘어가지 않습니다. 이는 기존 writer/ACK 계약의
서술 보완이며 runtime wire 형식 변경이나 새 실행·재검증 허가가 아닙니다.

연결당 queue는 1MiB 또는 frame 256개에 이르면 포화되며, plugin event frame은 하나에 1MiB로 제한합니다. 포화 시 event는 queueFull입니다. 일반 RPC 응답과 `command.completed` event는 크기 제한이 없어 queue가 포화되지 않았으면 1MiB를 넘어도 들어갑니다. 응답을 넣을 자리가 없으면 연결을 닫지 않고 그 연결의 reader가 자리가 날 때까지 기다립니다. 요청 한 줄은 64MiB까지 받습니다. client가 쓰기 방향만 닫았을 때 처리 중이던 요청의 응답은 전달하지만, v2 context가 있는 연결은 즉시 철회합니다. `rpc.batch` 안에서는 v2 method를 호출할 수 없습니다. writer는 자기 duplicated socket descriptor를 소유하며 dispatch source가 nonblocking send를 처리합니다. reader descriptor가 재사용돼도 old writer가 새 socket에 쓰지 않습니다. close는 generation/context/subscription을 먼저 철회하고 queue를 폐기한 뒤 socket을 shutdown합니다. callback은 main에 비동기로, 그 owner가 context를 받은 연결마다 한 번 전달됩니다. main은 writer drain을 기다리지 않습니다.

## Image 보호

manifest·debug dylib/bundle·reload/unload가 같은 admission registry를 사용합니다. 경로·device/inode·전체 파일 SHA·Mach-O UUID·plugin ID를 preflight하고 constructor 이전 예약을 수행합니다. init/constructor/callback을 호출하면서 registry lock을 보유하지 않습니다. 진행 중 중첩 install은 busy/duplicate로 거부합니다. SDK provider와 설치 image의 실제 handle을 process lifetime 동안 보유하며 SDK alias unload/reload/registry-only remove를 거부합니다. SDK 외부 native 코드가 직접 호출한 dlopen/dlclose를 차단하는 보장은 아닙니다. file identity가 loader 사용 시점까지 바뀌면 실패하며 이미 실행한 constructor의 rollback을 주장하지 않습니다.

SDK provider가 먼저 legacy 경로로 registry에 등록되어 있더라도 v2 설치 시 기존의
모든 일치 record를 lock 안에서 영구 pin으로 승격합니다. 별도 handle이 살아 있다는
이유만으로 alias unload/record 제거를 허용하지 않습니다.

## 일반 plugin method와 owned v2 method

`initV2`에 제공되는 legacy table의 `registerMethod`는 일반 plugin method에 유효합니다.
모든 method를 `registerMainRequestMethod`로 옮기지 않습니다. 후자는 실제 owned
main-request/context 권한이 필요한 경로이며 일반 handler에는 그 권한을 합성하지 않습니다.

`SpliceKitPluginRegistry.m` 하나가 SDK와 FCP-free core의 register/unregister, handler
copy/lookup, metadata와 일반 dispatch를 소유합니다. mutation은
`SpliceKitV2SetLegacyMethod`와 공유하는 sLock guard를 거칩니다. SDK mutation block은
sLock 안에서, handler copy·metadata의 shallow copy는 추가로 registry monitor 안에서
실행됩니다. 실제 plugin handler 호출은 두 lock을 해제한 뒤 실행합니다.
params 정규화와 일반 RPC 오류 형식도 공유합니다. scalar error는 최상위 `error`,
dictionary error는 기존 일반 RPC와 같이 `result.error`를 유지합니다. canonical v2
loader의 최상위 오류 형식이나 owned-context 우선순위를 바꾸지 않습니다.

`--case legacy-methods-wire`는 실제 fixture의 `initV2 → API.registerMethod`와
inherited-FD `ServeClientFd`를 통해 상태 변경, metadata copy, callback 중 재등록/해제,
일반 오류 형식과 owned method의 교체/해제 거부를 검증합니다. 제품 교차 smoke를
대신하거나 재실행하는 검증은 아닙니다.

### initV2 실패 rollback

동기 entry에서 수행한 일반 method mutation도 실패 후 method 철회 보장에 포함됩니다.
SDK는 실제 owner와 entry 실행 thread에 한정된 init scope를 만들고, 성공·NO·예외
모두 finally에서 scope를 해제합니다. 이는 owned request context나 별도 native 권한이
아닙니다. NO/예외이면 해당 scope의 mutation을 역순으로 compare-and-restore합니다.

SDK가 발급한 실제 record/reservation revision을 따로 비교하므로 실패한 entry가
기존 handler·metadata를 덮거나 해제했더라도 원래 binding을 복원합니다. 이후의
foreign-thread 교체/해제는 덮지 않습니다. 다른 thread가 이름예약만 갱신한 경우에도
자기 실패 handler·metadata는 철회하되 그 외부 예약은 보존합니다. 자기 revision이
여전히 현재인 신규 예약만 이전 상태로 되돌립니다.

별도 thread로 넘긴 bare legacy 호출에 init 귀속을 암묵 전파하거나 전역 owner를
추정하지 않습니다. 그러한 호출은 기존 외부/v1 호출로 남으며 owned-context 권한을
얻지 않습니다. explicit owner를 받는 owned API의 실패 정리는 그대로 유지합니다.

`--case init-rollback-wire`는 실제 NO/throw, prior binding 복원, pthread의 결정적
same-name 교체/해제, reservation-only 경합, 후속 entry의 이름 재사용과 scope 해제를
검증합니다. sleep·poll·제품 교차 smoke는 사용하지 않습니다.

## 오프라인 검증

`python3 tests/plugin_v2/run.py --output <자기 agent-work>/final-gate`가 production
`SpliceKitPluginV2.m`, `SpliceKitPluginV2Transport.m`, `SpliceKitPluginRegistry.m`, `SpliceKitRuntime.m`,
`SpliceKitPlugins.m`를 격리된 dylib로 컴파일하고 public-OS socketpair와 작은 fixture
dylib로 경계를 검증합니다. FCP의 SDK/private initializer와 전체 SDK의 app constructor는
로드하지 않습니다. logger는 no-op이고 builtin metadata catalog는 nil입니다.
object handle·swizzle·context 없는 `callMethod`·Lua 실행·예외 telemetry는 Support의
명시적 trap으로 남습니다. metadata catalog의 완전성과 실제 Sentry 동작은 검증하지 않습니다.
각 compile/run 명령·로그·입력 SHA를 output 아래에 보존합니다. `--case`는 수정 후
실패한 경계만 다시 실행하는 옵션입니다.

전체 SDK 후보는 준비된 Sentry framework를 명시적으로 결속한 `make all
BUILD_DIR=<자기 agent-work>/build SENTRY_FRAMEWORK_DIR=<준비된 경로>`로만 빌드합니다.
기본 dependency recipe는 network fetch를 할 수 있으므로 준비된 framework target을
make의 `-o <framework 경로>`로 고정하고, 다운로드·설치·배치 target은 실행하지 않습니다.
오프라인 helper 성공은 실제 FCP의 event/native wait/XML 수용을 뜻하지 않습니다.

### BRAW 공통 코드와 full SDK 정적 검증

`ab609755188dad03601d8e4911856424df28f32f`는 SDK 독립 공통 코드 8개 원문
block만 같은 `.mm` 안에서 이동합니다. 17개 공통 함수는 Raw SDK conditional
밖에 있고, 전체 156개 global C 함수의 body와 signature는 변경하지 않습니다.
AVFoundation probe는 공통 helper를 사용하며 bootstrap은 기존 UTI/AV hook의
conditional variant 정의 뒤에 있습니다. Raw SDK 전용 구현과 기존 SDK-absent
variant를 새 stub으로 바꾸거나 decoder/default/bundle/phase/hook 조건을 바꾸지 않습니다.

이 commit의 image에는 SpliceKit 자체 symbol 네 개가 unresolved로 남아 있었습니다.
C++ 이름 두 개(`SpliceKit_log`, `SpliceKit_executeOnMainThread`)는 immersive preview의
import를 C linkage로 묶어 해결했습니다. BRAW 이름 두 개
(`SpliceKitBRAWLookupPathForFormatDescription`, `SpliceKitBRAW_GetScaledDimensions`)는
Raw SDK가 없는 variant에만 빠져 있던 정의를 추가해 해결했습니다. 그 variant에는 경로
registry를 채우는 AV hook이 없으므로 lookup은 항상 nil이고, 크기 조회는 0과 NO를
반환합니다. BRAW decode는 Raw SDK header가 있는 환경에서 빌드해야 동작합니다.

Makefile guard는 `SpliceKitBRAW*`와 C++ mangled 이름도 검사합니다. 따라서 `make all`이
성공하면 SpliceKit 자체 symbol은 모두 해결된 상태입니다.

2026-12-22에 이 상태의 universal image를 격리한 FCP 12.4 사본(arm64)에 넣어
검증했습니다. pinned v2 설치·중복/실패 응답·보호·연결별 event·unsubscribe·연결 종료와
일반 편집 RPC를 확인했습니다. 실제 BRAW decode와 x86_64 실행은 검증하지 않았습니다.

준비된 공식 Sentry 9.10.0 macOS framework의 실제 binary는 universal static archive입니다.
SDK에 정적으로 링크되므로 별도 `Sentry.framework` load command를 기대하지 않습니다.
정적 링크 성공은 Sentry 초기화·telemetry 동작이나 FCP native 수용의 증명이 아닙니다.

bootstrap의 기존 Toolbox helper 호출도 그대로입니다. 다만
`SpliceKitBRAWToolboxCheck.m`의 validator는 이미 `#if 0` 안에 있고 활성 helper는
`YES`를 반환합니다. 이번 이동은 이 상태를 변경하지 않았으며 실제 receipt·소유권
검증이 활성화됐거나 성공했다고 주장하지 않습니다.

원 proof `c3bbd1ec…`의 `closureBoundaries.existingExternalSDKIndependent`에 있는
`Real receipt check`는 기존 helper의 linkage와 동일 body 보존만 뜻합니다.
이 표현은 실제 receipt/signature/ownership 검증이 활성화됐거나 통과했다는 근거가
아니며, 그런 의미로 사용하지 않습니다. 원 proof는 덮어쓰지 않고 이 문단과
append-only manifest의 명시적 정정으로 해당 해석을 대체합니다.

### 제품 통합 helper 재사용

runner의 `compile-integration-helper`가 만든 `plugin-v2-helper`는 inherited Unix
stream FD 하나를 decimal argv로 받습니다. 부모가 `socketpair()`를 만들고 자식에
한쪽 FD만 상속하여 `<helper> <fd>`로 실행합니다. 부모는 반대쪽에서 기존 NDJSON
route를 보내며 마지막에는 socket을 닫고 자식 종료를 기다립니다. listener·주소·
포트·서비스와 SDK/FCP app constructor가 없습니다.

helper는 실제 `SpliceKitV2ServeClientFd`와 main run loop를 사용합니다. canonical v2
load/status와 owned method/events는 production transport/dispatch/queue가 처리합니다.
일반 method와 plugin introspection은 SDK와 같은 production registry/dispatcher가
처리합니다. debug loader가 legacy fallback에 도달하면 여전히 trap합니다. 지원하지 않는
FCP builtin은 명시적 오류를 반환합니다. 실제 SDK의 builtin 우선순위와 FCP 전처리는
Server에 남아 있으며 headless helper가 전체 builtin catalog나 native 동작을 재현하지 않습니다.

제품의 public-ObjC FF stand-in을 합성하려면 `plugin-v2-helper.inputs.json`에 기록된
동일 compile/link 명령에 제품 소유 stand-in `.m`/object를 추가하고 output만 자기
store로 바꿉니다. 정상 반환/예외 제어는 제품 stand-in의 실제 계약을 따릅니다.
controls/adapter는 기존 공식 loader wire로 로드하고, owner/context/identity는
SDK가 발급합니다. 내부 static 함수·가짜 owner/context dictionary·상수 pin proof를
만들 필요가 없습니다. helper source와 production core dylib·fixture·header·입력/
link 명령의 SHA를 후보 manifest로 함께 고정해야 합니다.
