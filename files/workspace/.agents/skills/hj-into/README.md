# hj-into (로컬 판)

원본: <https://github.com/jha0313/skills_repo/tree/main/into> 커밋 `1ca1b0d`, MIT([LICENSE](LICENSE)).

원본과 다른 점:

- ELI5 말투를 뺐다: `SKILL.md`, `formats/concept.md`, `formats/codebase.md`.
- `formats/terms.md`(용어)를 더했다. 내용은 `reframe` 스킬의 절차로 만들고, 용어마다 에이전트에 끼치는 영향을 적는다.
- `formats/report.md`(작업 보고서)를 더했다. hj-team 프리셋의 `reporter` role이 이 포맷을 따른다. 보고서 규칙은 여기서 고친다.
- `SKILL.md`에 `argument-hint`를 더했다. `/hj-into ` 뒤에 포맷·깊이·자료 자리가 회색으로 보인다. 포맷을 더하거나 이름을 바꾸면 이 줄도 고친다.
- Claude Code mod(`.claude-plugin/`, `hooks/`)를 더했다. `~/.claude/skills/hj-into`에 `.claude-plugin`이 있으면 Claude Code가 이 폴더를 plugin으로도 읽는다. `hooks/register.ts`의 `prompt.autocomplete` 훅이 `/hj-into p` + Tab에 포맷을, 포맷 다음에 깊이를 채운다. 포맷 목록과 설명은 `formats/*.md`의 파일 이름과 첫 제목에서 읽는다. 깊이 세 개는 `SKILL.md`와 같게 손으로 맞춘다.
- 원본 README는 넣지 않았다.
