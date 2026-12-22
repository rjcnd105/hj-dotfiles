import type { EngineInterface, PromptAutocompleteSuggestion, Register } from 'claude-code'

type Row = PromptAutocompleteSuggestion

const COMMAND = /^\/hj-into\s+/

// The depth levels SKILL.md names, in its order.
const LEVELS: readonly Row[] = [
  { text: '간단히', description: '기본 깊이' },
  { text: '자세히', description: '간단히에 칸을 더한다' },
  { text: '아주 자세히', description: '자세히에 칸을 더한다' },
]
const LEVEL_WORDS = new Set(['간단히', '자세히', '아주'])

/**
 * Rows for the token typed after `/hj-into`: formats until one is given, then
 * levels until one is given. Nothing once a word is neither (the material).
 */
export function suggest(head: string, token: string, formats: readonly Row[]): Row[] {
  const command = COMMAND.exec(head)
  if (command === null) return []

  const words = head.slice(command[0].length).split(/\s+/).filter(Boolean)
  const names = new Set(formats.map(f => f.text))
  if (!words.every(w => names.has(w) || LEVEL_WORDS.has(w))) return []

  const rows = [
    ...(words.some(w => names.has(w)) ? [] : formats),
    ...(words.some(w => w === '간단히' || w === '자세히') ? [] : LEVELS),
  ]
  const typed = token.toLowerCase()

  return rows
    .filter(r => r.text.toLowerCase().startsWith(typed))
    .map(r => ({ ...r, label: r.text, text: `${r.text} ` }))
}

// One row per formats/<name>.md, described by its first heading.
async function loadFormats($: EngineInterface): Promise<Row[]> {
  const dir = `${$.plugin.root}/formats`
  const names = (await $.fs.list(dir))
    .filter(f => f.kind === 'file' && f.name.endsWith('.md'))
    .map(f => f.name.slice(0, -'.md'.length))
    .sort()

  return Promise.all(
    names.map(async name => {
      const head = await $.fs.read(`${dir}/${name}.md`, { length: 256 })
      const title = /^#\s+(.+)/.exec(head)?.[1]?.trim()

      return title === undefined ? { text: name } : { text: name, description: title }
    }),
  )
}

export const register: Register = on => {
  let formats: Promise<Row[]> | undefined

  on('prompt.autocomplete', async ($, e, next) => {
    const below = next(e)
    if (!COMMAND.test(e.text)) return below

    formats ??= loadFormats($).catch(() => {
      formats = undefined
      return []
    })
    const mine = suggest(e.text.slice(0, e.start), e.token, await formats)
    const { suggestions } = await below

    return { suggestions: [...suggestions, ...mine] }
  })
}
