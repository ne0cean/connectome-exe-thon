# mcpfs PoC — mock 전용 MCP 파일시스템

이 선택형 PoC는 기존 `mcp/server.mjs`를 [OpenAI `mcpfs`](https://github.com/openai/mcpfs)의 Linux FUSE 파일시스템으로 노출하고, 마운트된 `tools/verify_price`에서 mock 결과 한 건을 읽어 봅니다. 기본 MCP 서버·앱 동작은 바꾸지 않으며 mcpfs 소스나 의존성을 이 저장소에 포함하지 않습니다.

`mcpfs` upstream은 스스로를 **개발자 데모이며 운영 준비가 되지 않았다**고 설명합니다. 마운트 때 서버 카탈로그를 조회하고, read-only mount여도 실행 가능한 도구는 서버 측 동작을 일으킬 수 있습니다. 이 예제는 격리·평가용일 뿐 운영 연결의 권고가 아닙니다.

## 준비와 실행

Linux, Node.js 20+, Rust/Cargo, Bash, `/dev/fuse` 접근 권한, `mountpoint`, `findmnt`, `fusermount3`, `rmdir`, `ps`, GNU `timeout`이 필요합니다. 예제는 upstream 커밋 `48b359f59fb58b7d679594d42dadaa205fd2e62c`에서 확인한 CLI를 사용합니다.

```bash
git clone https://github.com/openai/mcpfs.git /tmp/openai-mcpfs
git -C /tmp/openai-mcpfs checkout 48b359f59fb58b7d679594d42dadaa205fd2e62c
(cd /tmp/openai-mcpfs && cargo build --workspace --locked --release)
MCPFS_BIN=/tmp/openai-mcpfs/target/release/mcpfs-fusefs ./examples/mcpfs/run.sh
```

스크립트는 `MCPFS_BIN`이 절대경로의 일반 파일이며 실행 가능한지만 확인하고, 바이너리의 커밋이나 신원은 검증하지 않습니다. 위 예시처럼 사용자가 직접 pinned upstream 빌드를 제공해야 합니다. `verify_price` outcome 요청은 30초로 제한되며 실패 시 MCPFS 로그를 stderr로 출력합니다. 성공 응답 JSON의 `receipt.method.provider`가 `mock`인지 구조적으로 확인합니다. 이는 응답 형태에 대한 smoke check일 뿐 영수증의 서명·판정 정확성을 검증하지는 않습니다. timeout은 FUSE 클라이언트 요청을 제한하지만 서버 측 작업이 즉시 취소됨을 보장하지 않으며, 진행 중인 호출에서 Ctrl-C/TERM 처리는 최대 약 35초 지연될 수 있습니다. `/dev/fuse` 권한이 없으면 실행되지 않고, `TMPDIR`가 저장소 안을 가리키면 시작을 거부합니다.

## 격리 경계와 한계

- MCPFS와 MCP 서버에는 호스트의 `PATH`, 임시 `HOME`·`TMPDIR`, 그리고 예제의 고정된 `VERIFIER_*` 값만 전달합니다. 프로세스는 빈 임시 HOME에서 시작하므로 호출자의 현재 작업 디렉터리를 cwd로 상속하지 않으며, `VERIFIER_NO_DOTENV=1`로 프로젝트 `.env` 로딩을 끕니다. 이는 환경·cwd 격리이지 filesystem sandbox는 아닙니다. 프로세스는 같은 OS 사용자 권한으로 동작하며 절대경로를 통해 호스트 파일시스템에서 그 권한으로 접근 가능한 파일을 읽을 수 있습니다. `PATH`는 `node`와 시스템 도구를 찾는 데 사용되므로 신뢰할 수 있는 셸 환경에서만 실행하세요. `.env`·Liner 자격증명·그 밖의 사용자 환경값은 전달하지 않습니다.
- `VERIFIER_NO_DOTENV=1`로 프로젝트 `.env` 로딩을 막고 `VERIFIER_PROVIDER=mock`으로 외부 조회를 하지 않는 mock provider를 고정합니다. `VERIFIER_AUTHORIZE_PROVIDERS=liner`로 허가 가능한 provider도 제한하므로 mock 결과는 결제를 authorise할 수 없습니다.
- 서명 키와 원장은 저장소 밖의 권한 제한된 임시 디렉터리에 만들어지고 정상 종료 시 제거됩니다.
- cleanup은 일반 unmount를 먼저 시도하고 실패 시 lazy unmount를 한 번 시도합니다. 그래도 mount가 남거나 mountpoint를 안전하게 비울 수 없으면 재귀 삭제하지 않고 임시 자료를 보존하며 exit 1을 반환합니다. 살아 있는 mcpfs 프로세스는 TERM을 보낸 뒤 최대 2초 기다리고, 이어 KILL 후 최대 2초 확인합니다. 그래도 종료되지 않으면 PID와 경로를 stderr에 남기고 임시 자료를 보존합니다.
- 이 데모는 mock outcome 요청 한 건만 호출합니다. 실제 조회 공급자, 외부 검증 호출, 결제 허가를 사용하지 않습니다. mcpfs 자체의 실험적 상태와 MCP 도구의 다른 부작용 가능성은 이 PoC로 해소되지 않습니다.
