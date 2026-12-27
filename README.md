# HPA 비교 실험: native HPA(CPU / 메모리) vs KEDA vs Prometheus 기반 HPA, 그리고 uvicorn worker 수

프로덕션 배포 전에 오토스케일링 설정이 부하에 어떻게 반응하는지 **짧게(시나리오당 약 5분)** 확인한 실험입니다.
절대 수치보다 **스케일 반응 속도, 지연 꼬리, 설정 간 트레이드오프**를 비교하는 것이 목적입니다.
모든 시나리오는 시나리오당 **1회 실행**이므로 작은 차이는 노이즈일 수 있습니다.

![replicas](results/replicas.png)

## TL;DR

- **공정 비교 (추가 실험)**: 시작 용량을 8파드로 같게 맞추고 같은 ramp 부하를 줬을 때, HPA 없이 고정 8파드와 CPU HPA(min 8, max 10)의 p95 는 각각 65.6 ms, 66.1 ms 로 사실상 같았습니다. HPA 는 피크에서 10 까지 늘었지만 지연은 바뀌지 않았습니다. 앞선 비교에서 HPA 가 느려 보였던 것은 HPA 자체가 아니라 **1파드에서 시작해 램프 중에 스케일해야 했던 조건** 때문입니다(§4-2).
- **CPU HPA 가 가장 빨리 반응**했습니다 (첫 스케일 아웃 55s). 메모리 HPA 는 70s, Prometheus 를 거치는 KEDA / prometheus-adapter 경로는 약 68–69s 였습니다. Prometheus 경로는 scrape 주기와 `rate(...[1m])` 윈도우 때문에 지연이 추가됩니다.
- **지연 꼬리는 스케일 아웃 지연이 지배**했습니다. 부하 램프 동안 한 파드(약 50 rps 한계)에 큐가 쌓여 p95 가 5–10 s 까지 올라갔습니다. CPU HPA 의 p95 가 5.2 s 로 가장 낮았습니다.
- **파드 안 worker 를 늘리는 것은 처리량 이득이 거의 없었습니다.** 같은 2 코어에서 `1 pod × 5 worker` 는 p95 3.9 s 로 포화됐고, `2 pod × 1 worker` 는 p95 50 ms 였습니다. 원인은 keep-alive 연결이 worker 하나에 몰리는 것이었고 로컬 Docker 에서도 재현했습니다 (아래 §5).
- **스트레스 (500rps, 8파드 한계 초과)**: 고정 8파드와 HPA(min 8)는 실패 0%로 버텼고 p95 는 707 ms / 644 ms 였습니다. **HPA(min 1)는 실패율 58.7%** 였습니다. 1파드가 CPU 한도에 붙자 readiness probe 가 타임아웃으로 실패해 파드가 Ready 에서 빠졌고, HPA 는 "준비된 파드가 없어 메트릭을 못 받았다"며 약 3분 동안 스케일하지 못했습니다(§4-3). 앞의 "실패 0%" 결론은 120rps 램프에만 해당합니다.
- **가용성**: 120rps 램프의 6개 시나리오는 **요청 실패 0%, 재시작 0회, 준비된 파드 0개 구간 없음**이었습니다. 단, 스케일 아웃 중 spec 대비 준비되지 않은 파드가 있던 시간이 9~12 s 있었고(용량 부족 구간), k6 가 보내지 못한 요청(dropped)이 최대 60건 있었습니다. 가용성 손실은 실패가 아니라 **지연**으로 나타났습니다(§4-1).
- **1 worker 기동은 약 0.26 s, 5 worker 기동은 약 0.6 s (idle) ~ 1.3 s (부하 중 스케일 아웃)** 였습니다. 파드 생성부터 Ready 까지는 2–3 s 였습니다.
- 메모리 HPA 는 이 실험에서 축소(scale-in)가 관찰되지 않았습니다. 파이썬 프로세스의 RSS 는 해제 후에도 OS 에 바로 돌아가지 않기 때문입니다.

## 1. 질문

1. CPU HPA 와 메모리 HPA 는 같은 부하에서 어떻게 다르게 반응하는가?
2. KEDA(Prometheus 트리거)와 "Grafana 패널과 같은 PromQL 을 prometheus-adapter 로 HPA 에 연결한" 방식은 HPA 와 비교해 얼마나 빨리 반응하는가?
3. FastAPI 를 `uvicorn --workers 5` 로 띄울 때 컨테이너가 Ready 가 되기까지 얼마나 걸리는가?
4. 같은 CPU 예산에서 파드 안 worker 수를 늘리는 것과 파드(레플리카) 수를 늘리는 것은 latency 와 처리량에 어떤 차이가 있는가?

## 2. 환경

| 항목 | 값 |
|---|---|
| 클러스터 | 기존 kind 클러스터 `ops-lab` (kindest/node v1.32.2, 워커 2개 + control-plane 1개), 네임스페이스 `lab` |
| 노드 역할 | `ops-lab-worker`: `lab-role=app` (앱 파드), `ops-lab-worker2`: `lab-role=loadgen` (k6) |
| 호스트 | WSL2, 32 vCPU, 30 GiB RAM |
| 앱 | FastAPI 0.115 / uvicorn 0.32 / Python 3.12-slim, `prometheus-client` 멀티프로세스 |
| 부하 | k6 0.57, `ramping-arrival-rate` (열린 모델: 서버가 느려도 요청률이 유지됨) |
| 메트릭 | metrics-server, kube-prometheus-stack (Prometheus scrape 5s, Grafana), prometheus-adapter, KEDA 2.21 |

앱 엔드포인트
- `/cpu?ms=20`: 이벤트 루프를 막는 CPU 바운드 작업 (worker 1개는 한 번에 요청 1개만 처리)
- `/mem?mb=16&hold=3`: 16 MiB 를 실제로 touch 하고 3초 보유 후 해제
- `/metrics`: 멀티프로세스 집계

공통 설정
- HPA 는 전부 `minReplicas=1`, `maxReplicas=10`, scale-down 안정화 60초 (기본 300초는 4분 실험에서 축소를 볼 수 없어서 통일)
- 파드: CPU request `500m` / limit `1`, memory request `512Mi` / limit `1Gi`
  - memory request 를 처음 계획의 256Mi 에서 512Mi 로 바꿨습니다. 5 worker 의 idle RSS 가 약 185Mi 라서 256Mi 로 잡으면 idle 상태에서도 72% 로 잡혀 HPA 가 처음부터 반응하기 때문입니다.
- 부하 프로파일 `ramp`(약 4.7분): 10 rps → 120 rps 램프(60s) → 120 rps 유지(90s) → 10 rps(60s) → 10 rps(40s)
- 부하 프로파일 `mem`: 2 → 10 rps (유지 90s) → 2 rps. `/mem` 은 hold 3s 라서 in-flight 메모리가 약 480 MiB 까지 쌓입니다.
- 부하 프로파일 `fixed`: 60 rps 120s 고정 (worker 실험용)

## 3. 시나리오

| ID | 스케일러 | 메트릭 | 부하 | 목적 |
|---|---|---|---|---|
| a-cpu-hpa | native HPA | CPU 사용률 50% (request 대비) | ramp `/cpu` | 기준선 (CPU) |
| b-mem-hpa | native HPA | 메모리 사용률 70% (request 대비) | mem `/mem` | 기준선 (메모리) |
| c-keda | KEDA ScaledObject | `sum(rate(http_requests_total[1m]))` 를 파드당 평균 20 rps | ramp `/cpu` | KEDA 경로 |
| d-prom-hpa | HPA + prometheus-adapter | 같은 PromQL 계열을 `http_rps_per_pod`(목표 20) 로 노출 | ramp `/cpu` | "Grafana 식" HPA |
| w1-1pod-5wrk | 고정 1 파드 | - | fixed 60 rps | 파드 1개 × worker 5, CPU 2 코어 |
| w2-2pod-1wrk | 고정 2 파드 | - | fixed 60 rps | 파드 2개 × worker 1, 각 CPU 1 코어 (총 2 코어, W1 과 동일 예산) |

> 해석 메모: "Grafana HPA" 는 Grafana 를 직접 HPA 에 연결한 것이 아니라, Grafana 패널과 같은 PromQL 을 prometheus-adapter 로 custom metric 으로 노출해 HPA 가 읽게 한 방식으로 구현했습니다.

## 4. 결과

측정 항목
- **scale-out**: k6 시작 후 `spec.replicas` 가 처음 증가한 시각
- **peak**: 최대 replicas
- **pod create→Ready**: 파드 생성부터 Ready 까지 (중앙값 / 최대)
- **p50/p95/p99**: k6 가 기록한 요청 지연 (ms)

| scenario | scale-out (s) | peak replicas | pod create→Ready median/max (s) | rps | p50 ms | p95 ms | p99 ms | fail % | dropped iters |
|---|---|---|---|---|---|---|---|---|---|
| a-cpu-hpa | 55 | 8 | 3.0 / 3.0 | 68.4 | 42 | 5242 | 5415 | 0 | 10 |
| b-mem-hpa | 70 | 6 | 2.0 / 2.0 | 6.1 | 3002 | 3009 | 3012 | 0 | 0 |
| c-keda | 69 | 6 | 2.0 / 2.0 | 68.2 | 387 | 10188 | 10519 | 0 | 60 |
| d-prom-hpa | 68 | 6 | 2.0 / 2.0 | 68.3 | 131 | 6763 | 6987 | 0 | 20 |
| w1-1pod-5wrk | 고정 | 1 | – | 55.1 | 3462 | 3895 | 3943 | 0 | 1 |
| w2-2pod-1wrk | 고정 | 2 | – | 55.7 | 41 | 50 | 77 | 0 | 0 |

- b-mem-hpa 의 지연은 `hold=3s` 가 그대로 더해진 값이라 **지연 비교에는 쓰지 않습니다**. 이 시나리오는 스케일 타임라인만 봅니다.
- 원자료: `results/<scenario>/` (`timeline.csv`, `k6_summary.json`, `pods.json`, `worker_logs.txt`), 요약: `results/SUMMARY.md`

### 4-3. 스트레스: 500rps 피크 (8파드 한계 초과)

같은 파드 스펙, 프로파일 `stress`(10 → 500rps 60s 램프, 500rps 90s 유지, 10rps 복귀). 1파드당 약 50rps 를 훨씬 넘는 부하입니다.

| scenario | 최대 replicas | 준비 파드 최소 | 실패율 | p50 ms | p95 ms | p99 ms | max ms | dropped | 요청 수 |
|---|---|---|---|---|---|---|---|---|---|
| g-stress-fixed-8 | 8 (고정) | 8 | 0% | 178 | 707 | 968 | 1186 | 22 | 76,127 |
| h-stress-cpu-hpa-min8 | 10 | 8 | 0% | 324 | 644 | 721 | 925 | 15 | 76,134 |
| i-stress-cpu-hpa-min1 | 1 (스케일 실패) | 0 (약 3.2분) | **58.7%** | 0* | 10,449 | 18,716 | 30,001 | **34,358** | 41,791 |

\* 실패 요청이 연결 거부로 즉시 끝나서 p50 이 0 으로 나옵니다. 이 시나리오는 지연 수치가 의미 없고 실패율을 봐야 합니다.

**i 에서 일어난 일 (death spiral)**
1. 파드 1개가 CPU limit(1 코어)에 붙어 `/cpu` 작업이 큐에 쌓였습니다.
2. `/healthz` 응답이 1초 타임아웃을 넘겨 readiness probe 가 실패했고, 파드가 Service 엔드포인트에서 빠졌습니다.
3. HPA 이벤트: `did not receive metrics for targeted pods (pods might be unready)`. 준비된 파드가 없으니 HPA 가 스케일 결정을 내리지 못했습니다.
4. 부하가 떨어진 뒤에야 probe 가 통과했고, 그제서야 2로 스케일됐습니다(`SuccessfulRescale`, 약 3.5분 뒤).

**시사점**
- readiness probe 가 워커와 같은 이벤트 루프를 타면 CPU 포화 때 probe 자체가 실패합니다. probe 를 가볍게 하거나 `timeoutSeconds` 를 늘리고, liveness 와 readiness 를 분리해야 합니다.
- minReplicas 를 1로 두면 콜드 스타트보다 **스케일 판단이 막히는 것**이 더 큰 문제였습니다. 피크가 예상되면 min 을 올려 두는 것이 가용성을 실질적으로 지킵니다.
- 고정 8파드와 HPA(min 8)는 500rps 에서도 실패가 없었습니다. HPA 는 피크에서 10까지 늘었고 p95 는 고정 8파드와 비슷했습니다(707 → 644 ms, 1회 실행이라 노이즈일 수 있음).

### 4-2. 공정 비교: 고정 8파드 vs CPU HPA (min 8)

같은 ramp 프로파일, 같은 파드 스펙(WORKERS=5, CPU request 500m / limit 1), 시작 시 8파드 Ready 로 맞췄습니다.

| scenario | 최대 replicas | p50 ms | p95 ms | p99 ms | max ms | 실패율 | dropped |
|---|---|---|---|---|---|---|---|
| e-fixed-8 (HPA 없음, 8 고정) | 8 | 40.8 | 65.6 | 77.5 | 114.7 | 0% | 0 |
| f-cpu-hpa-min8 (CPU HPA, min 8, max 10) | 10 | 41.1 | 66.1 | 85.0 | 137.2 | 0% | 0 |

- 두 결과는 노이즈 범위에서 같습니다. 고정 8파드는 이 부하(최대 120rps)를 충분히 감당했고, HPA 는 피크에서 2파드를 더 늘렸지만 이미 여유가 있어서 체감 차이가 없었습니다.
- 앞선 A(CPU HPA, min 1)는 같은 부하에서 p95 5.2 s 였습니다. 차이는 전부 **시작 용량**(1파드 vs 8파드)에서 나왔습니다. 즉 반응형 스케일링은 "미리 준비된 용량"을 대신할 수 없습니다.
- 실무적 결론: 트래픽 램프가 예상되면 HPA 의 `minReplicas` 를 올려 두는 것이 가장 큰 효과를 냅니다. HPA 는 예상 밖의 급증에 대한 안전망으로 두는 것이 맞습니다.
- 한계: 이 결과는 CPU 바운드 `/cpu` 에 한정되고, 시나리오당 1회 실행입니다.

### 4-1. 가용성

가용성은 세 가지 관점으로 봤습니다.

| scenario | 요청 실패율 | 재시작 | 준비된 파드 0 인 샘플 | spec 대비 ready 부족 시간 (s) | k6 dropped (보내지 못한 요청) |
|---|---|---|---|---|---|
| a-cpu-hpa | 0% (19,139 요청) | 0 | 0 | 12 | 10 |
| b-mem-hpa | 0% (1,729 요청) | 0 | 0 | 10 | 0 |
| c-keda | 0% (19,089 요청) | 0 | 0 | 9 | 60 |
| d-prom-hpa | 0% (19,129 요청) | 0 | 0 | 11 | 20 |
| w1-1pod-5wrk | 0% (7,798 요청) | 0 | 0 | 0 | 1 |
| w2-2pod-1wrk | 0% (7,799 요청) | 0 | 0 | 0 | 0 |

- **실패율**: 120rps 램프에서는 모든 요청이 HTTP 200 으로 끝났고 k6 의 30s 타임아웃도 한 번도 걸리지 않았습니다(최대 지연 약 10.8 s). 500rps 스트레스 결과는 §4-3 을 보세요.
- **파드 가용성**: 전 구간에서 준비된 파드가 최소 1개 이상이었습니다. W2 는 최소 2개였습니다.
- **용량 부족 구간**: 스케일 아웃 중 새 파드가 Ready 가 되기 전까지 spec 보다 ready 가 적은 시간입니다. 2~3 s 기동 시간이 여러 번 겹쳐서 약 10 s 가 됩니다. 실패로 나타나진 않았지만 이 시간 동안 큐가 쌓여 지연이 튑니다.
- **dropped**: k6 가 VU 부족으로 보내지 못한 요청입니다. 서버가 거절한 것은 아니지만 사용자가 보면 요청이 빠진 것과 같아서 가용성 손실로 셉니다. C(KEDA)가 가장 많았습니다(60).
- **지연 기반 가용성**: SLO 를 "요청 지연 1 s 이하"로 잡으면 A 는 p95 5.2 s 라서 최소 5% 이상이 1 s 를 넘습니다. 정확한 비율은 요청별 데이터가 필요해서 이 실험에서는 계산하지 않았습니다. W1 은 60 rps 를 못 따라가서 사실상 SLO 를 대부분 놓칩니다.

**결론**: 120rps 부하에서는 어떤 설정도 요청을 실패시키지 않았습니다. 500rps 에서는 min 1 HPA 만 실패했습니다(§4-3). 차이는 "느린 가용성"에서 났습니다. 스케일 아웃 지연이 짧은 CPU HPA 가 가장 적은 지연 꼬리를 보였고, Prometheus 경로(C, D)는 dropped 요청이 더 많았습니다. 프로덕션에서는 요청별 SLO 준수율을 k6 의 threshold 나 Grafana 쿼리로 따로 측정하는 것을 권장합니다.

### 기동 시간 (worker 수별)

| 측정 | worker 1 | worker 5 |
|---|---|---|
| 로컬 `docker run` → 첫 `/healthz` 200 (3회 평균) | 0.43 s | 0.49 s |
| 클러스터, 컨테이너 시작 → 워커 ready (앱 로그, idle 파드) | 0.26 s | 0.60 s |
| 클러스터, 컨테이너 시작 → 워커 ready (HPA 스케일 아웃 중, 부하 상태) | – | 1.06–1.26 s |
| 파드 생성 → Ready (이미지 캐시 있음) | 약 2 s | 2–3 s |

## 5. 해석

**Q1. CPU HPA vs 메모리 HPA.** 첫 스케일 아웃은 CPU 55 s, 메모리 70 s 였습니다. 메모리는 `/mem` 요청이 쌓여서 RSS 가 목표 70%(약 358 MiB)를 넘은 뒤에야 반응했습니다. 이 실험에서 메모리 HPA 는 peak 6 까지 늘었지만 부하 종료 후 1 로 줄지 않았습니다(창 끝까지 6 유지). 파이썬 할당 메모리는 해제 후에도 바로 OS 로 돌아가지 않기 때문에 메모리 HPA 는 scale-in 이 잘 안 되는 경향이 있습니다. 실서비스에서 메모리를 쓴다면 request 를 실제 idle 값보다 충분히 크게 잡아야 합니다.

**Q2. KEDA vs prometheus-adapter HPA vs CPU.** 두 Prometheus 경로는 CPU 보다 약 13–14 s 늦게 반응했습니다. 지연 원인은 Prometheus scrape(5s) + `rate(...[1m])` 윈도우 + HPA 동기화 주기(15s)입니다. 둘의 차이(p50 387 ms vs 131 ms, p95 10.2 s vs 6.8 s)는 **시나리오당 1회 결과**라서 방식의 차이라고 단정할 수 없습니다. 같은 수준의 노이즈로 보는 것이 맞습니다. KEDA 는 scale-to-zero 와 다양한 트리거가 장점이고, 이 실험에서는 HPA 와 실질적인 반응 차이가 없었습니다.

**Q3. 기동 시간.** 파드 기동은 짧습니다. 1 worker 는 0.26 s, 5 worker 는 0.6 s (idle)~1.3 s (부하 중) 였습니다. 파드 생성부터 Ready 까지도 2–3 s 입니다. 따라서 **스케일 아웃 지연은 기동이 아니라 메트릭 수집 + HPA 주기 + 부하 램프가 지배합니다.** 대신 worker 수가 늘수록 기동 비용과 메모리(idle 185 MiB, 5 프로세스)가 같이 늘어납니다.

**Q4. worker 수 vs 레플리카 수 (가장 중요한 발견).** 같은 2 코어 예산에서:
- `1 pod × 5 worker`: 60 rps 를 못 따라가 55 rps 에서 포화, p50 3.5 s. CPU 평균 사용량은 1.2 코어로 **CPU 는 포화되지 않았습니다.**
- `2 pod × 1 worker`: p50 41 ms, p95 50 ms, p99 77 ms.

원인은 uvicorn 의 공유 소켓 accept 방식입니다. 로컬 Docker 에서 같은 이미지로 확인했습니다.
- keep-alive 연결 1개, 3개, 10개 모두 **단 하나의 worker(pid 14)가 100% 처리**했습니다.
- 그래서 `workers=5` 여도 실효 처리량은 worker 1개 수준(≈50 rps @ 20 ms)에 머물렀습니다 (로컬: `workers=5` 55 rps, `workers=1` 46 rps 포화).

즉 **한 파드 안의 worker 를 늘려 처리량을 얻는 것은 기대하기 어렵고, 레플리카를 늘리는 쪽(서비스 레벨 분산)이 CPU 바운드 워크로드에서 더 예측 가능합니다.** 기동 비용도 1 worker 가 훨씬 작습니다. 이 결론은 CPU 바운드 `/cpu` 에 한정됩니다. I/O 바운드 async 워크로드는 테스트하지 않았습니다.

## 6. 가설 판정

| 가설 | 판정 | 근거 |
|---|---|---|
| H1: CPU HPA 가 메모리 HPA 보다 빨리 반응 | 지지 | 55 s vs 70 s |
| H2: KEDA 와 prometheus-adapter 경로는 비슷하게 반응 | 대체로 지지 | 68 s vs 69 s. 지연 꼬리 차이는 단일 실행이라 노이즈 가능 |
| H3: worker 5개는 기동을 늘리고 처리량은 늘리지 않음 | 지지 (예상보다 강함) | 기동 0.26→0.6–1.3 s, 처리량은 오히려 1 worker 두 파드보다 나쁨 |
| H4: 같은 CPU 에서 파드를 쪼개는 편이 세밀하고 나음 | 지지 | W2 p95 50 ms vs W1 3.9 s (두 조건 모두 고정 레플리카) |
| H5: 시작 용량이 같으면 HPA 가 고정 레플리카보다 나쁘지 않다 | 지지 | e-fixed-8 p95 65.6 ms vs f-cpu-hpa-min8 66.1 ms |
| H6: 과부하에서 min 1 HPA 는 readiness 실패로 스케일이 막혀 가용성이 떨어진다 | 지지 | i 실패율 58.7%, 준비 파드 0 약 3.2분, HPA 이벤트 `pods might be unready` |

## 7. 한계

- 시나리오당 1회 실행. 반복 통계 없음.
- **scale-in 은 완전히 관측하지 못했습니다.** 샘플러가 k6 종료 직후 멈춰서 축소 구간이 대부분 빠졌습니다(A 의 8→7 등 일부만 보임). 축소 시간은 측정값이 없습니다.
- 단일 호스트 WSL2 + 공유 노드. 절대 latency 는 환경에 의존하므로 **상대 비교**만 해석합니다.
- k6 는 열린 모델로 부하를 줍니다. 서버가 밀리면 큐가 쌓이므로 p95 가 "스케일 지연"을 강하게 반영합니다.
- 실험 중 `ops-lab` 클러스터를 공유했으므로 다른 워크로드의 영향이 섞였을 수 있습니다.

## 8. 실험 중 바뀐 것 (계획 대비)

- 처음에는 새 kind 클러스터 `hpa-lab` 를 만들려 했으나 `fs.inotify.max_user_instances=128` 한도 때문에 kubelet 이 뜨지 않았습니다. 호스트 sudo 가 필요해서 기존 `ops-lab` 클러스터를 사용했습니다.
- `ops-lab` 에 추가한 것: metrics-server, kube-prometheus-stack(네임스페이스 `monitoring`), prometheus-adapter, KEDA(네임스페이스 `keda`), 네임스페이스 `lab`, 워커 노드 라벨 2개, 앱 이미지 로드.
- memory request 256Mi → 512Mi (위 §2 참고).
- 샘플러 버그 등으로 첫 실행이 무효였고 전체를 다시 돌렸습니다. 최종 결과는 마지막 실행본입니다.

## 9. 재현

```bash
# 0) 클러스터 kind 로 노드 라벨을 달아 둔 상태에서 (ops-lab 예시)
kubectl label node ops-lab-worker lab-role=app --overwrite
kubectl label node ops-lab-worker2 lab-role=loadgen --overwrite

# 1) 스택 설치 (metrics-server, kube-prometheus-stack, prometheus-adapter, KEDA, 앱 이미지 로드)
#    설치 스크립트의 kind 클러스터 이름은 ops-lab 기준입니다.
scripts/install.sh

# 2) 전체 실험 (약 35분, 순차 실행)
scripts/run_all.sh

# 2-1) 공정 비교 (고정 8파드 vs HPA min 8), 약 11분
scripts/run_fair.sh

# 2-2) 스트레스 500rps (고정 8 / HPA min 8 / HPA min 1), 약 16분
scripts/run_stress.sh

# 3) 결과 요약 + 차트
python3 scripts/analyze.py

# 기동 시간 (로컬 Docker)
scripts/local_startup.sh 1 3 ; scripts/local_startup.sh 5 3
```

정리(필요할 때만):
```bash
kubectl delete ns lab
helm uninstall kps -n monitoring; helm uninstall prom-adapter -n monitoring; helm uninstall keda -n keda; helm uninstall metrics-server -n kube-system
kubectl label node ops-lab-worker lab-role- ; kubectl label node ops-lab-worker2 lab-role-
```

## 파일

- `app/` 앱, Dockerfile, entrypoint (worker 수는 `WORKERS` 환경변수)
- `k8s/` 매니페스트 (앱, ServiceMonitor, HPA ×3, ScaledObject, prometheus-adapter 값, k6 Job, kps 값)
- `loadtest/load.js` k6 스크립트 (프로파일 `ramp`, `mem`, `fixed`, `smoke`)
- `grafana/dashboard.json` Grafana 대시보드
- `scripts/` 설치, 시나리오 실행, 전체 실행, 분석, 로컬 기동 측정
- `results/` 원자료, `SUMMARY.md`, `replicas.png`
