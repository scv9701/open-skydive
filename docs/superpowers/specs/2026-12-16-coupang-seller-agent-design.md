# CoupangPilot — AI 쿠팡셀러 데스크탑 에이전트

**Date:** 2026-12-16
**Status:** Draft — 승인 대기

---

## 1. Intent & Why

쿠팡 셀러들은 매일 Wing(seller.coupang.com)에서 상품 등록, 가격 조정, 리뷰 답글, 광고 관리, 데이터 수집을 반복한다. 상품 50개 운영하는 셀러 기준, 하루 2~4시간을 단순 반복 작업에 쓴다.

기존 셀러 툴(셀러봇, 아이템스카우트, 셀러마스터)은 API 기반이거나 크롤링이라 기능이 제한적이고, Akamai Bot Manager에 막히기 쉽다.

**CoupangPilot**은 OpenAI Skydive 방식의 AI 데스크탑 에이전트다. 진짜 브라우저에서 진짜 마우스/키보드로 쿠팡 Wing을 사람처럼 조작한다. 봇 탐지에 안 걸리고, API 없는 기능(리뷰 답글, 광고, 데이터 수집)도 전부 가능하다.

**타겟:** 쿠팡 셀러 (일반 사용자). 월 구독 모델로 판매.
**플랫폼:** macOS + Windows 동시 지원 (Electron).

---

## 2. Goals / Non-Goals / Anti-Goals

### Goals
- 쿠팡 Wing 웹에서 할 수 있는 모든 작업을 AI가 대신 수행
- Akamai Bot Manager에 탐지되지 않음 (사람과 동일한 입력 방식)
- 셀러가 한국어 음성 또는 텍스트로 명령 ("이 상품 가격 500원 내려줘")
- 맥/윈도우 동시 출시, 원클릭 설치
- 월 구독 과금 (사용량 기반 또는 정액)

### Non-Goals (v1에서)
- 모바일 지원
- 쿠팡 외 플랫폼 (네이버 스마트스토어, 11번가 등) — v2에서
- 쿠팡 Open API 연동 (웹 조작으로 충분)
- 자체 LLM 학습/파인튜닝

### Anti-Goals
- 가짜 리뷰 작성, 경쟁사 방해, 가격 담합 등 정책 위반 도구가 되는 것
- 셀러 계정 정보를 우리 서버로 전송하는 것 (로그인은 로컬에서만)
- Akamai를 "뚫는" 도구로 마케팅하는 것 (우리는 자동화 도구, 해킹 도구 아님)

---

## 3. Constraints

1. **쿠팡 Wing은 Akamai Bot Manager로 보호됨** — DOM 조작, CDP, Puppeteer/Playwright 직접 사용 불가. OS 레벨 입력만 허용.
2. **셀러 대부분 윈도우 사용** — 윈도우 지원 필수. 맥 전용은 시장 10% 미만.
3. **셀러는 비개발자** — CLI 없음, API 키 입력 없음. 앱 설치 → 로그인 → 바로 사용.
4. **쿠팡 Wing UI는 수시로 변경됨** — 하드코딩된 셀렉터 의존 불가. AI가 화면을 보고 적응해야 함.
5. **셀러 계정 보안** — 로그인 세션은 로컬에만 존재. 우리 서버로 쿠키/비밀번호 전송 금지.
6. **open-skydive는 MIT 라이선스** — 상업적 사용 가능, 원본 저작권 표시 필요.

---

## 4. Approaches

### Approach A: Electron + 내장 BrowserView + OS 레벨 입력 ← **선택**

```
┌─── CoupangPilot (Electron) ───────────────────────────────┐
│                                                            │
│  ┌─ Main UI ──────────┐  ┌─ BrowserView ──────────────┐  │
│  │ 대시보드            │  │ 쿠팡 Wing                   │  │
│  │ 태스크 목록         │  │ (일반 Chromium — CDP 없음)  │  │
│  │ 설정/과금           │  │                             │  │
│  │ 채팅 인터페이스     │  │  ← 화면 캡처 (OS API)       │  │
│  │                    │  │  ← 접근성 트리 (OS API)      │  │
│  │                    │  │  → 마우스/키보드 (OS API)    │  │
│  └────────────────────┘  └─────────────────────────────┘  │
│                                                            │
│  ┌─ Agent Core ───────────────────────────────────────┐   │
│  │ Rust (open-skydive 포크) or Node native addon      │   │
│  │  - 화면 분석 (캡처 + AX/UIA 트리)                   │   │
│  │  - 액션 생성 & 파이프라인 실행                       │   │
│  │  - 자연스러운 입력 시뮬레이션                        │   │
│  │  - Safety gate                                     │   │
│  └────────────────────────────────────────────────────┘   │
│                               │                            │
│                    Claude API (클라우드)                    │
└────────────────────────────────────────────────────────────┘
```

**장점:**
- 맥/윈도우 하나의 Electron 앱으로 동시 커버
- BrowserView는 일반 Chromium — Akamai가 볼 때 일반 브라우저
- 입력은 OS 레벨 → `isTrusted: true`, webdriver 플래그 없음
- 쿠팡 Wing UI가 바뀌어도 AI가 화면 보고 적응
- 셀러 로그인은 BrowserView에서 직접 (우리 서버 경유 안 함)

**단점:**
- OS별 네이티브 입력 모듈 필요 (mac: CGEvent, win: SendInput)
- Electron 앱 사이즈 큼 (~200MB)
- 접근성 트리 품질이 OS/브라우저 버전에 따라 다름

**왜 이걸 선택:**
- 쿠팡 Wing은 100% 웹 → 데스크탑 전체 조작 불필요
- Akamai 우회가 아키텍처 레벨에서 보장됨
- 크로스플랫폼 한 번에 해결
- open-skydive의 핵심 로직 (agent loop, streaming parser, safety gate) 재사용 가능

### Approach B: 네이티브 데스크탑 에이전트 (open-skydive 그대로)

macOS는 Swift+Rust 그대로, Windows는 C#+Rust로 새로 작성. 데스크탑 전체 조작.

**탈락 이유:** 개발량 2배, 쿠팡은 웹만 쓰면 되므로 과잉, 윈도우 쪽 처음부터 짜야 함.

### Approach C: 브라우저 확장 (Chrome Extension)

Chrome 확장으로 쿠팡 Wing 페이지에 주입.

**탈락 이유:** content script는 DOM 조작 → Akamai 탐지 가능, MV3 제한으로 백그라운드 작업 어려움, 셀러가 확장 설치하는 것보다 앱이 직관적.

---

## 5. Architecture Detail

### 5.1 Electron Shell

```
electron-app/
├── main/                    # Main process
│   ├── app.ts              # 앱 라이프사이클
│   ├── browser-view.ts     # 쿠팡 Wing BrowserView 관리
│   ├── native-input.ts     # OS 레벨 입력 (N-API addon)
│   ├── screen-capture.ts   # 화면 캡처 (N-API addon)
│   ├── agent-bridge.ts     # Agent core와 NDJSON 통신
│   ├── auth.ts             # 구독 인증 (우리 서버)
│   └── updater.ts          # 자동 업데이트
├── renderer/                # UI (React)
│   ├── Dashboard.tsx       # 메인 대시보드
│   ├── TaskList.tsx        # 실행 중/완료 태스크
│   ├── Chat.tsx            # 채팅 인터페이스 (명령 입력)
│   ├── Settings.tsx        # 설정
│   └── DataView.tsx        # 수집 데이터 뷰어
├── native/                  # N-API C/C++ addons
│   ├── input-mac.mm        # macOS: CGEvent
│   ├── input-win.cpp       # Windows: SendInput
│   ├── ax-mac.mm           # macOS: AXUIElement
│   ├── uia-win.cpp         # Windows: UI Automation
│   ├── capture-mac.mm      # macOS: ScreenCaptureKit
│   └── capture-win.cpp     # Windows: DXGI/WGC
└── agent/                   # Rust core (open-skydive 포크)
    └── (NDJSON over stdio, 기존 구조 유지)
```

### 5.2 Anti-Detection Layer (자연스러운 입력)

```typescript
// 모든 입력은 OS 레벨 API로 전송
interface NaturalInput {
  // 마우스: 베지어 커브 궤적, 가변 속도
  moveMouse(from: Point, to: Point, opts?: {
    curve: 'bezier' | 'human',    // 궤적 타입
    duration: [80, 300],           // ms 범위 (랜덤)
    jitter: 1.5,                   // px 미세 흔들림
    overshoot: 0.15,               // 15% 확률로 살짝 지나쳤다 돌아옴
  }): Promise<void>

  // 클릭: 자연스러운 press-release 간격
  click(point: Point, opts?: {
    pressMs: [40, 120],            // 누르고 있는 시간
    preDelay: [30, 150],           // 클릭 전 대기
  }): Promise<void>

  // 타이핑: 불규칙 간격, 오타+정정
  type(text: string, opts?: {
    charDelay: [50, 200],          // 글자 간 ms
    wordPause: [200, 500],         // 단어 간 추가 대기
    typoRate: 0.02,                // 2% 확률 오타 후 backspace
  }): Promise<void>

  // 스크롤: 가변 속도, 관성
  scroll(dy: number, opts?: {
    steps: [3, 8],                 // 스크롤 나눠서
    stepDelay: [20, 60],
  }): Promise<void>
}
```

### 5.3 화면 인식 (Perception)

**이중 채널:**

1. **접근성 트리 (Primary)** — 텍스트, 버튼, 입력 필드 등 구조화된 정보
   - macOS: AXUIElement API (BrowserView의 Chromium이 노출)
   - Windows: UI Automation API
   - 장점: 정확한 텍스트, 클릭 가능한 요소 ID
   - 한계: 캔버스/이미지 내 텍스트 못 읽음

2. **화면 캡처 + Vision (Secondary)** — 시각적 레이아웃
   - BrowserView 영역만 캡처 (전체 화면 아님)
   - FrameDiffer로 변화 감지 (open-skydive 포크)
   - 변화 영역 JPEG crop → Claude vision으로 분석
   - 장점: 그래프, 차트, 이미지 내 텍스트 읽기 가능
   - 한계: 토큰 소모, 지연 추가

**병합 로직:** 접근성 트리로 구조 파악 + crop으로 시각 정보 보충. 접근성 트리만으로 충분한 작업은 vision 스킵 (토큰 절약).

### 5.4 Agent Core (open-skydive 포크 수정사항)

| 모듈 | 현재 (open-skydive) | 변경 |
|------|-------------------|------|
| `llm.rs` | vLLM 로컬 기본 | Claude API 기본, GPT 보조 |
| `agent.rs` | 범용 에이전트 루프 | 쿠팡 태스크 프리셋 추가 |
| `protocol.rs` | NDJSON 범용 | 쿠팡 전용 액션 타입 추가 (수집, 등록 등) |
| `safety.rs` | 범용 키워드 | 쿠팡 맥락 (결제, 삭제 → 확인 필수) |
| `prompt.rs` | 범용 시스템 프롬프트 | 쿠팡 Wing 전문 프롬프트 |
| `live.rs` | 타임라인 | 그대로 사용 (append-only, prefix cache) |
| **NEW** `coupang.rs` | — | 쿠팡 도메인 로직 (페이지 탐지, 데이터 파싱) |
| **NEW** `human_input.rs` | — | 자연스러운 입력 시뮬레이션 로직 |

### 5.5 LLM 백엔드

```
사용자 명령
    │
    ▼
[프롬프트 조립]
    │
    ├─ 시스템: 쿠팡 Wing 전문 에이전트 프롬프트
    │          (Wing 페이지 구조, 메뉴 위치, 용어 사전)
    ├─ 타임라인: 이전 화면 + 액션 + 결과 (append-only)
    ├─ 현재 화면: 접근성 트리 + (optional) 변화 영역 crop
    └─ 사용자 명령: "이 상품 가격 500원 내려줘"
    │
    ▼
[Claude API — claude-sonnet-5-5 기본]
    │
    ▼
[액션 스트리밍 파싱 → 파이프라인 실행]
```

**모델 선택:**
- 기본: `claude-sonnet-5-5` — 속도/비용/성능 균형
- 복잡한 작업: `claude-opus-5-5` — 멀티스텝 추론 필요 시
- Vision: Claude native vision — crop 분석

**비용 최적화:**
- 접근성 트리 텍스트만으로 가능한 작업은 vision 호출 안 함
- 프롬프트 캐시 (append-only 타임라인 → 프리픽스 캐시 히트율 90%+)
- 반복 작업은 패턴 학습 → 토큰 사용 감소

---

## 6. Core Features (v1)

### 6.1 데이터 수집

셀러가 명령하면 쿠팡 Wing에서 수집 가능한 모든 데이터를 긁어옴:

| 데이터 | 소스 페이지 | 수집 방식 |
|--------|-----------|----------|
| 내 상품 목록 (이름, SKU, 가격, 재고, 상태) | Wing > 상품관리 | 접근성 트리 |
| 판매 현황 (일별/주별/월별 매출, 주문수) | Wing > 매출분석 | 접근성 트리 + 차트 crop |
| 주문 목록 (주문번호, 상품, 수량, 배송상태) | Wing > 주문관리 | 접근성 트리 |
| 리뷰 (별점, 내용, 작성자, 날짜) | Wing > 리뷰관리 | 접근성 트리 |
| 광고 성과 (노출, 클릭, ROAS, 비용) | Wing > 광고센터 | 접근성 트리 + 차트 crop |
| 정산 내역 | Wing > 정산관리 | 접근성 트리 |
| 경쟁 상품 가격 (쿠팡 검색) | coupang.com 검색 | 접근성 트리 |

**수집 결과:** 로컬 SQLite에 저장, 대시보드에서 테이블/차트로 표시, CSV/Excel 내보내기.

### 6.2 리뷰 관리

- 새 리뷰 알림 → 셀러에게 알림
- AI가 리뷰 내용 분석 → 답글 초안 생성
- 셀러 확인 후 "답글 달아줘" → Wing에서 직접 입력
- 부정 리뷰 우선 대응, 긍정 리뷰 감사 답글
- **Safety:** 답글 전송 전 반드시 셀러 확인 (confirm dialog)

### 6.3 광고 관리

- CPC 광고 현황 수집 (키워드별 노출/클릭/ROAS)
- 셀러 명령: "ROAS 2 미만인 키워드 입찰가 100원 내려줘"
- AI가 Wing 광고센터에서 해당 키워드 찾아서 조정
- **Safety:** 금액 변경은 반드시 확인

### 6.4 상품 관리

- 가격 일괄 변경: "전 상품 5% 할인해줘"
- 재고 업데이트: "이 상품 품절 처리해줘"
- 상품 등록: 셀러가 정보 주면 Wing에서 입력 (v1은 반자동)

### 6.5 자연어 채팅 인터페이스

```
셀러: "오늘 매출 얼마야?"
AI: [Wing 매출분석 페이지 이동 → 데이터 읽기]
    "오늘 매출 1,234,500원이야. 어제 대비 15% 올랐어."

셀러: "리뷰 새로 달린 거 있어?"
AI: [Wing 리뷰관리 이동 → 미답변 리뷰 수집]
    "3개 새 리뷰. 1개 별 1개짜리 있는데 답글 초안 써줄까?"

셀러: "ㅇㅇ 써줘"
AI: [답글 초안 생성 → 셀러에게 보여줌]
    "이렇게 답글 달까? [초안 표시] 수정할 거 있으면 말해."

셀러: "ㅇㅋ 달아"
AI: [Wing에서 답글 입력 → 전송]
    "답글 달았어."
```

---

## 7. Anti-Detection Design

### 7.1 원칙

Akamai를 "뚫는" 게 아니라, 사람과 구분 불가능한 입력을 보내는 것.

### 7.2 BrowserView 환경

- **일반 Chromium**: Electron의 BrowserView는 일반 Chromium과 동일한 fingerprint
- **CDP 비사용**: 화면 읽기에 Chrome DevTools Protocol 사용 안 함
- **webdriver 없음**: `navigator.webdriver === undefined`
- **확장 프로그램 없음**: content script 주입 안 함

### 7.3 입력 시뮬레이션

| 항목 | 구현 |
|------|------|
| 마우스 이동 | 베지어 커브 (control point 2~3개), 속도 가변 (시작/끝 느리게) |
| 마우스 미세 떨림 | 1~2px 가우시안 노이즈 |
| 오버슈트 | 15% 확률로 타겟 3~8px 지나쳤다 돌아옴 |
| 클릭 타이밍 | press 40~120ms, pre-delay 30~150ms |
| 더블클릭 | 간격 80~160ms (사람 평균 100ms) |
| 타이핑 속도 | 한글 50~200ms/자, 영어 30~150ms/자 |
| 타이핑 오타 | 2% 확률 인접 키 → backspace → 정정 |
| 단어 간 쉬는 시간 | 200~500ms |
| 스크롤 | 3~8단계로 나눠서, 단계별 20~60ms, 감속 |
| 페이지 간 이동 | 300ms~1.5s 대기 (페이지 로딩 "보는" 시간) |
| 세션 패턴 | 30~60분 작업 후 2~5분 쉬기 (장시간 연속 방지) |

### 7.4 Fingerprint 관리

- Electron 앱 자체 User-Agent (Chromium 버전 최신 유지)
- TLS fingerprint는 Chromium 네이티브 (JA3 정상)
- canvas/WebGL fingerprint 조작 안 함 (조작 자체가 탐지 대상)
- 화면 해상도, 타임존, 언어 → OS 설정 그대로 (셀러 본인 PC)

### 7.5 Akamai Challenge 대응 (일반 브라우저도 막히는 케이스)

쿠팡은 최근 Akamai Bot Manager를 강화해서 일반 Chrome에서도 간헐적으로 challenge가 뜬다. 원인:

- **Sensor data 수집 스크립트** — Akamai가 주입하는 `_abck` 쿠키 + 센서 JS
- **행동 점수** — 로그인 직후 빠른 페이지 이동, 짧은 체류 시간
- **IP 평판** — 데이터센터 IP, VPN, 같은 IP에서 과다 요청

**대응 전략:**

| 케이스 | 대응 |
|--------|------|
| 센서 JS 실행 | BrowserView는 일반 Chromium이므로 JS 정상 실행 → `_abck` 쿠키 자동 생성 |
| 행동 점수 낮음 | 자연스러운 타이밍 + 페이지 체류 시간 확보 (최소 2~5초) |
| Challenge 화면 감지 | 접근성 트리에서 "보안 문자" / "verify" 감지 → 셀러에게 직접 풀도록 알림 + 대기 |
| IP 평판 문제 | 셀러 본인 PC/IP 사용 → 평판 양호. 앱 내에서 프록시/VPN 사용 금지 안내 |
| rate limiting | 요청 간격 조절 (페이지 이동 최소 3초), 세션당 최대 요청 수 제한 |

**핵심:** Akamai 센서 JS가 정상 실행되는 환경 + 사람처럼 행동하는 타이밍 = challenge 발생 최소화. challenge가 떠도 셀러가 직접 한 번만 풀면 세션 유지.

---

## 8. Data & Privacy

- **셀러 로그인**: BrowserView에서 직접 로그인. 쿠키는 Electron 로컬 스토리지에만 저장.
- **수집 데이터**: 로컬 SQLite (`~/CoupangPilot/data.db`). 우리 서버로 전송 안 함.
- **LLM 호출**: 접근성 트리 텍스트 + crop 이미지 → Claude API로 전송. 개인정보(이름, 주소, 전화번호) 마스킹 후 전송.
- **구독 인증**: 이메일 + 라이선스 키만 우리 서버와 통신.
- **로그**: 로컬 파일 (`~/Library/Logs/CoupangPilot/` 또는 `%APPDATA%/CoupangPilot/logs/`), 7일 보관 후 자동 삭제.

---

## 9. Monetization

### 가격안

| 플랜 | 가격 | 포함 |
|------|------|------|
| Basic | 월 29,000원 | 데이터 수집, 일 50회 AI 명령 |
| Pro | 월 59,000원 | 무제한 AI 명령, 리뷰 자동답글, 광고 관리 |
| Business | 월 99,000원 | 멀티 계정, 예약 작업, 우선 지원 |

**비용 구조:**
- Claude API: 명령당 ~$0.01~0.05 (소넷 기준, 캐시 히트 시)
- 일 50회 기준: 월 $15~75 → 29,000원에서도 마진 가능
- 서버: 인증 서버만 (경량, 월 $20 이하)

---

## 10. Tech Stack

| 레이어 | 기술 |
|--------|------|
| Shell | Electron 33+ (Chromium 최신) |
| UI | React + TypeScript |
| Agent Core | Rust (open-skydive 포크, tokio, reqwest, serde) |
| Native Input (mac) | Objective-C++ (CGEvent, AXUIElement, ScreenCaptureKit) |
| Native Input (win) | C++ (SendInput, UIAutomation, DXGI/WGC) |
| N-API Bridge | napi-rs 또는 node-addon-api |
| LLM | Claude API (sonnet-5-5 기본, opus-5-5 fallback) |
| Local DB | SQLite (better-sqlite3) |
| Auth | 자체 서버 (라이선스 키 검증) |
| Update | electron-updater (auto-update) |
| Build | electron-builder (mac: dmg/pkg, win: nsis/msi) |
| Code Sign | Apple Developer ID + Windows EV certificate |

---

## 11. Development Phases

### Phase 1: Foundation (2주)
- [ ] Electron 프로젝트 셋업 (React + TypeScript)
- [ ] BrowserView로 쿠팡 Wing 로딩 확인
- [ ] macOS 네이티브 입력 모듈 (CGEvent → N-API)
- [ ] open-skydive Rust core NDJSON 연결
- [ ] Claude API 백엔드 추가 (`llm.rs` 수정)
- [ ] 기본 채팅 UI

### Phase 2: Perception & Input (2주)
- [ ] macOS 접근성 트리 읽기 (BrowserView의 Chromium AX)
- [ ] 화면 캡처 + FrameDiffer 포팅
- [ ] 자연스러운 입력 시뮬레이션 (베지어, 타이밍, 오타)
- [ ] 쿠팡 Wing 전용 시스템 프롬프트
- [ ] 기본 태스크 실행 (페이지 이동, 클릭, 입력)

### Phase 3: 쿠팡 기능 (2주)
- [ ] 데이터 수집 (상품, 매출, 주문, 리뷰)
- [ ] 로컬 SQLite 저장 + 대시보드 뷰어
- [ ] 리뷰 답글 (초안 생성 + 확인 + 전송)
- [ ] 가격/재고 변경
- [ ] Safety gate (금액 변경, 전송 → 확인 필수)

### Phase 4: Windows & Polish (2주)
- [ ] Windows 네이티브 입력 (SendInput, UI Automation)
- [ ] Windows 화면 캡처 (DXGI/WGC)
- [ ] 크로스플랫폼 테스트
- [ ] 광고 관리 기능
- [ ] CSV/Excel 내보내기

### Phase 5: 출시 준비 (1주)
- [ ] 구독 인증 서버
- [ ] 자동 업데이트
- [ ] 코드 사이닝 (mac + win)
- [ ] 랜딩 페이지
- [ ] 베타 테스트 (셀러 5~10명)

**총 예상: 9주 (약 2개월)**

---

## 12. Risks

| 리스크 | 확률 | 임팩트 | 대응 |
|--------|------|--------|------|
| 쿠팡이 Akamai 정책 강화 | 중 | 높음 | OS 레벨 입력이면 원칙적으로 탐지 불가. 모니터링 체계 구축 |
| 쿠팡 Wing UI 대폭 변경 | 중 | 중 | AI가 화면 보고 적응 (하드코딩 없음). 프롬프트 업데이트로 대응 |
| Claude API 비용 급등 | 낮 | 중 | GPT 백엔드 보조, 로컬 모델 fallback |
| 쿠팡 이용약관 위반 소지 | 중 | 높음 | 법률 검토 필수. "자동화 도구"는 약관 회색지대. 사용자 책임 고지 |
| Electron 접근성 트리 품질 | 중 | 중 | vision fallback (crop 분석). Chromium --force-renderer-accessibility |

---

## 13. Builder Notes (빌더 체크 결과)

### 내가 결정한 것 (builder's call)
- **Electron BrowserView AX 접근**: macOS에서 `AXUIElement`로 BrowserView의 Chromium 접근성 트리를 읽으려면 `--force-renderer-accessibility` 플래그가 필요. Electron main process에서 `app.commandLine.appendSwitch('force-renderer-accessibility')` 추가. Windows에서는 UI Automation이 Chromium의 IAccessible2를 자동 노출하므로 별도 처리 불필요.
- **에러 복구 전략**: 네트워크 끊김, 세션 만료, Wing 500 에러 → 3회 재시도 + 셀러 알림. Claude API 타임아웃 → 15초 제한 + exponential backoff. BrowserView 크래시 → 자동 재생성 + 쿠키 복원 (Electron session persistence).
- **접근성 트리 vs CDP 하이브리드**: 접근성 트리만으로 부족한 경우 (동적 로딩 테이블 등), BrowserView 내부에서 `webContents.executeJavaScript()`로 DOM 쿼리 가능. 이건 CDP가 아니라 Electron 내부 IPC이므로 Akamai 탐지 대상 아님. 단, 최소한으로만 사용하고 주력은 접근성 트리.

### 형이 결정해야 할 것
- 없음 — 현재 범위에서 추가 결정 사항 없음.

### 남은 구현 항목
- Rust core와 Electron 간 NDJSON 브릿지 세부 구현
- 쿠팡 Wing 페이지별 접근성 트리 품질 테스트 (실제 Wing 로그인 후)
- 개인정보 마스킹 정확한 범위 (주문자명, 전화번호, 주소)
- 구독 서버 인프라 선택 (Supabase / 직접 구축)
- 베지어 커브 파라미터 튜닝 (실제 Akamai 테스트)
- 쿠팡 이용약관 법률 검토 결과에 따른 기능 조정
