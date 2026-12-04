# Jenkins 운영

`server/docker-compose-jenkins.yml`로 Jenkins를 기동합니다. 운영 포트는 `8700`입니다. 배포 작업은 SSH로 명령을 실행합니다.

## 호스트 경로

| 경로 | 준비할 내용 |
| --- | --- |
| `/data/jenkins` | Jenkins 홈입니다. 컨테이너의 UID/GID `1000:1000`이 읽고 쓸 수 있어야 합니다. |
| `/data/jenkins-deploy-ssh` | 배포 SSH 개인 키와 검증된 `known_hosts`를 둡니다. UID/GID는 `1000:1000`이며 디렉터리는 `0700`, 파일은 `0600`으로 설정합니다. 컨테이너에는 읽기 전용으로 연결합니다. |

## 이미지 교체

1. 새 활동을 받지 않도록 Jenkins의 종료 준비 모드를 켜고 실행 중인 작업이 끝날 때까지 기다립니다.
2. 업그레이드 전 이미지와 일관된 Jenkins 홈 백업을 보관합니다. 복구 키는 별도로 보호합니다.
3. 운영 배포 경로가 차단된 환경에서 홈 사본을 복구하고, 새 코어에 맞는 플러그인과 작업 설정을 검증합니다. 기존 홈의 플러그인은 Jenkins 홈에 저장되므로 이미지 빌드와 별도로 갱신합니다.
4. 저장소 루트에서 아래 명령으로 Jenkins만 교체합니다.

   ```sh
   docker compose -f server/docker-compose-jenkins.yml build jenkins
   docker compose -f server/docker-compose-jenkins.yml up -d --no-deps --wait jenkins
   ```

5. 로그인, Git 체크아웃, GitHub 웹훅, 배포 SSH를 확인합니다. 롤백할 때는 교체 전 이미지와 해당 시점의 홈을 함께 복구합니다.
