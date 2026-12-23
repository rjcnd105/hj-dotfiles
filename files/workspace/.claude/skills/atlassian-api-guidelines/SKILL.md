---
name: atlassian-api-guidelines
description: "Jira 티켓 생성/검색/조회/상태변경, Bitbucket PR 생성/읽기/머지/승인 등 Atlassian API 작업 시 활성화. JQL 쿼리, q 파라미터를 통한 서버 사이드 필터링 필수. 'jira 티켓 만들어줘', 'jira 이슈 검색', 'bitbucket pr 생성', 'pr 머지해줘', 'pr 승인' 등의 요청에 사용."
license: MIT
metadata:
  audience: developers
  category: api-best-practices
  triggers: jira, bitbucket, ticket, issue, pr, pullrequest, merge, approve
---

**PR 생성은 `simple-pr` 스킬 우선.** 이 문서의 Bitbucket API는 `simple-pr`이 다루지 않는 작업에 쓴다.

## 핵심 원칙

### 1. 서버 사이드 필터링

전체를 받아 클라이언트에서 거르면 느리고 호출 한도를 많이 쓰므로 서버에서 거른다.

- **Jira:** JQL(Jira Query Language)로 서버에서 필터링
- **Bitbucket:** `q` 파라미터로 서버에서 필터링

### 2. 명세서 참조 방법

특정 엔드포인트의 정확한 스펙이 필요하면:

1. **웹 검색으로 해당 엔드포인트만 찾기** (권장 - 토큰 절약)
2. 또는 아래 Swagger URL에서 필요한 부분만 확인:

| 서비스 | Swagger URL |
|--------|-------------|
| Jira Cloud | `https://dac-static.atlassian.com/cloud/jira/platform/swagger-v3.v3.json` |
| Bitbucket Cloud | `https://dac-static.atlassian.com/cloud/bitbucket/swagger.v3.json` |

⚠️ **주의:** 전체 Swagger 파일을 읽지 말 것! 수백만 토큰을 소비함.

### 3. 페이지네이션

| 서비스 | 필드 |
|--------|------|
| Jira 이슈 검색 (`/search/jql`) | `nextPageToken`, `maxResults`, `isLast` (`total` 없음) |
| Jira 그 밖의 목록 | `startAt`, `maxResults`, `total` |
| Bitbucket | `pagelen`, `page`, `next` |

### 4. 환경 변수 설정

👉 **`.env.template` 파일을 참조하여 환경 변수를 설정할 것**

| 변수명 | 용도 | 예시 |
|--------|------|------|
| `ATLASSIAN_EMAIL` | Atlassian 계정 이메일 | `your_email@provider.com` |
| `JIRA_HOST` | Jira 인스턴스 URL | `https://your-jira-host.atlassian.net` |
| `JIRA_API_TOKEN` | Jira API 토큰 | - |
| `BITBUCKET_WORKSPACE` | Bitbucket 워크스페이스 | `your_workspace` |
| `BITBUCKET_REPO_SLUG` | Bitbucket 레포지토리 슬러그 | `your_reposlug` |
| `BITBUCKET_API_TOKEN` | Bitbucket API 토큰 | - |

### 5. 인증

- **Jira/Bitbucket Cloud:** Basic Auth (email + API token) 또는 OAuth 2.0
- Authorization 헤더: `Basic base64(ATLASSIAN_EMAIL:API_TOKEN)`

## 자주 사용하는 API 요약

### Jira 주요 작업

👉 **상세 정보: `jira-endpoints.md` 참조**

- 이슈 검색 (JQL 필수)
- 이슈 생성/조회/수정
- 상태 전환 (Transition)
- 댓글 추가
- 담당자 변경

### Bitbucket 주요 작업 (읽기/PR 위주)

👉 **상세 정보: `bitbucket-endpoints.md` 참조**

- PR 생성/조회/목록
- PR 머지/승인/거절
- PR 코멘트
- 레포지토리 조회
- 브랜치/커밋 조회

⚠️ **레포지토리 설정 변경 API는 사용하지 말 것**

## 터미널 API 호출 예시 (curl)

### Bitbucket 브랜치 검색

```bash
curl -u "$ATLASSIAN_EMAIL:$BITBUCKET_API_TOKEN" \
  "https://api.bitbucket.org/2.0/repositories/$BITBUCKET_WORKSPACE/$BITBUCKET_REPO_SLUG/refs/branches?q=name~\"PROJ-123\""
```

### Bitbucket PR 목록 조회 (서버 필터링)

```bash
# source 브랜치로 필터링
curl -u "$ATLASSIAN_EMAIL:$BITBUCKET_API_TOKEN" \
  "https://api.bitbucket.org/2.0/repositories/$BITBUCKET_WORKSPACE/$BITBUCKET_REPO_SLUG/pullrequests?q=source.branch.name~\"PROJ-123\"&state=ALL&sort=-created_on&pagelen=20"

# destination 브랜치 추가 필터링
curl -u "$ATLASSIAN_EMAIL:$BITBUCKET_API_TOKEN" \
  "https://api.bitbucket.org/2.0/repositories/$BITBUCKET_WORKSPACE/$BITBUCKET_REPO_SLUG/pullrequests?q=source.branch.name~\"PROJ-123\"%20AND%20destination.branch.name~\"main\"&state=ALL"
```

### Bitbucket PR 생성

```bash
curl -u "$ATLASSIAN_EMAIL:$BITBUCKET_API_TOKEN" \
  -X POST \
  -H "Content-Type: application/json" \
  "https://api.bitbucket.org/2.0/repositories/$BITBUCKET_WORKSPACE/$BITBUCKET_REPO_SLUG/pullrequests" \
  -d '{
    "title": "[PROJ-123] PR 제목",
    "source": { "branch": { "name": "feature/PROJ-123" } },
    "destination": { "branch": { "name": "main" } }
  }'
```

### Jira 이슈 조회

```bash
curl -u "$ATLASSIAN_EMAIL:$JIRA_API_TOKEN" \
  -H "Accept: application/json" \
  "$JIRA_HOST/rest/api/3/issue/PROJ-123"
```

### Jira 이슈 검색 (JQL)

```bash
curl -u "$ATLASSIAN_EMAIL:$JIRA_API_TOKEN" \
  -H "Accept: application/json" \
  "$JIRA_HOST/rest/api/3/search/jql?jql=project=PROJ%20AND%20status=\"In%20Progress\"&maxResults=10&fields=summary,status"
```

### Jira 이슈 생성

```bash
curl -u "$ATLASSIAN_EMAIL:$JIRA_API_TOKEN" \
  -X POST \
  -H "Content-Type: application/json" \
  "$JIRA_HOST/rest/api/3/issue" \
  -d '{
    "fields": {
      "project": { "key": "PROJ" },
      "summary": "이슈 제목",
      "issuetype": { "name": "Task" }
    }
  }'
```

### Jira 이슈 상태 전환

```bash
# 1. 가능한 전환 목록 조회
curl -u "$ATLASSIAN_EMAIL:$JIRA_API_TOKEN" \
  "$JIRA_HOST/rest/api/3/issue/PROJ-123/transitions"

# 2. 상태 전환 실행
curl -u "$ATLASSIAN_EMAIL:$JIRA_API_TOKEN" \
  -X POST \
  -H "Content-Type: application/json" \
  "$JIRA_HOST/rest/api/3/issue/PROJ-123/transitions" \
  -d '{ "transition": { "id": "31" } }'
```
