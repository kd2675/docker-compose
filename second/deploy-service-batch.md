# service-batch 순차 배포

10180과 10181은 같은 `kimd0/service-batch:latest` 이미지를 사용한다.
한 번만 빌드한다. 교체할 워커를 Eureka에서 `OUT_OF_SERVICE`로 표시하고 게이트웨이 후보에서 빠진 것을 확인한 뒤 종료한다. 새 워커가 게이트웨이 후보에 들어오면 다음 워커를 교체한다.

워커 정의는 `service-batch` 저장소의 `deploy/compose.10180.yaml`, `deploy/compose.10181.yaml`, `deploy/compose.backup-10182.yaml`에서 관리한다. 이 저장소의 기존 워커 Compose 경로는 Jenkins가 해당 정의를 읽는 참조다. 순차 배포 스크립트는 `service-batch`의 파일을 직접 사용한다.

배포 서버의 `~/.config/jenkins-deploy/service-batch-routing.env`에 내부 게이트웨이 헤더를 `SERVER_CLOUD_INTERNAL_HEADER`로 설정한다. 이 파일은 배포 계정만 읽을 수 있게 관리한다.

이 저장소에서 서버의 Bash로 스크립트를 전달해 실행할 수 있다.

```sh
ssh -T -o BatchMode=yes -o ConnectTimeout=10 -p 122 \
  kimd0@kimd0.iptime.org 'bash -se' \
  < second/deploy-service-batch.sh
```

서버에 이 파일을 반영했다면 다음 명령으로도 실행할 수 있다.

```sh
ssh -T -o BatchMode=yes -o ConnectTimeout=10 -p 122 \
  kimd0@kimd0.iptime.org \
  'bash /data/git/docker-compose/second/deploy-service-batch.sh'
```

`-T`는 비대화형 배포에서 불필요한 PTY 할당을 끈다. `bash -se`가 실행 셸과 오류 종료를 명시한다. `BatchMode=yes`는 키 인증을 사용하며 인증 실패 시 비밀번호 입력을 기다리지 않는다.

## 뉴스 검색 설정

두 워커의 기본 Compose에 `init: true`가 설정되어 있다. 기존 `~/.config/docker-compose/service-batch-init/` 오버레이는 파일이 있는 경우 적용한다. 배포 스크립트는 Python 3으로 최종 Compose 설정을 확인하고, 어느 워커든 `init: true`가 아니면 교체 전에 중단한다. 오버레이 경로는 `BATCH_INIT_OVERLAY_DIR`와 `NEWS_SEARCH_OVERLAY_DIR`로 지정할 수 있다.

`NEWS_SEARCH_ENABLED`를 생략하면 두 운영 워커의 설정을 읽는다. `true`일 때는 현재 워커에서 검색 API에 접근할 수 있고 키워드 초기 색인이 끝났는지 먼저 확인한다. `false`로 설정하면 뉴스 명령에서 검색 일시 중지 안내를 보낸다. 벡터 처리량과 문장 검색 응답은 검색 저장소의 검증 절차로 확인한다.

`BATCH_DURABLE_DISPATCH_ENABLED`와 `MATTERMOST_AUTOMATIC_CHANNEL_RESET_ENABLED`도 생략하면 현재 워커 설정을 사용한다. Compose는 각 워커에 종료 유예시간 75초를 준다.

## 기존 쉘과의 차이

- `up --wait --wait-timeout 300`의 컨테이너 헬스 체크와 게이트웨이의 실제 라우팅 목록을 함께 확인한다. 교체 전까지 다른 주 워커가 라우팅 가능해야 한다. 교체 시작 전에 중단돼 기존 컨테이너가 여전히 정상이라면 Eureka 상태 오버라이드를 해제한다.
- `build`를 교체 단계와 분리했다. 빌드 실패 시 현재 컨테이너들을 유지한다.
- 두 기동 명령 모두 `--no-build --pull never`로 방금 만든 로컬 이미지를 사용한다. `--force-recreate`로 교체를 명시하며, 실제 실행 이미지 ID가 빌드 이미지와 같은지도 검사한다.
- Dockerfile이 같이 컴파일하는 `common-core`, `common-database`, `common-log`, `service-batch`를 모두 `origin/master`로 fast-forward한다.
- 네 저장소의 작업 트리가 깨끗하고 `master`인지 확인한다. 로컬 커밋 때문에 fast-forward할 수 없는 경우도 중단한다. 모든 저장소의 fetch와 선행 커밋 확인 후 merge를 시작한다. 소스 변경은 자동으로 stash/reset하지 않는다.
- Jenkins의 `~/.local/state/jenkins-deploy/second.lock`을 사용한다. 잠금이 이미 잡혀 있으면 스크립트는 중단한다.
- `set +e`, `set +u`, 무조건적인 `exit 0` 없이 실제 실패 코드를 SSH 호출자에게 전달한다.

## 범위

이 스크립트는 이미 실행 중인 두 service-batch 인스턴스의 갱신용이다. 최초 설치나 고장 난 10181 복구용이 아니다. 실패하면 뒤 단계로 진행하지 않으며, 이미 교체한 컨테이너나 fast-forward한 소스를 자동으로 되돌리지는 않는다.

스케줄 변경은 `server-batch` 저장소에서 배포한다. 공통 Gradle 설정은 상위 `second` 저장소에서, 워커 Compose 변경은 `service-batch` 저장소에서 반영한다.

게이트웨이가 종료할 워커로 새 요청을 보내지 않는 것을 확인한 뒤 Compose의 75초 종료 유예시간을 적용한다. 이미 시작한 작업은 워커의 정상 종료 설정으로 마무리한다.

참고: [Docker Compose up 공식 옵션](https://docs.docker.com/reference/cli/docker/compose/up/).
