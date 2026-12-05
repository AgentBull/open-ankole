import { expect, test } from 'bun:test'
import { readdirSync, readFileSync } from 'node:fs'
import { join, relative } from 'node:path'

const libraryRoot = join(import.meta.dir, '../../library')
const officeSkillsRoot = join(libraryRoot, 'agent-plugins/office/skills')
/**
 * Office Skills name runtime locations through variables: `$ANKOLE_BUILTIN_SKILLS_ROOT`
 * for the library, `$HOME` for the Agent home, and plain `ankole-office` on PATH.
 */
const hostSpecific = [
  { pattern: /\/repo\/app\/library/, use: '$ANKOLE_BUILTIN_SKILLS_ROOT' },
  { pattern: /(?<![\w.-])\/workspace(?![\w-])/, use: '$HOME' },
  { pattern: /\/usr\/local\/bin\/ankole-office/, use: 'ankole-office' }
]

function* files(dir: string): Generator<string> {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === 'node_modules') continue
    const path = join(dir, entry.name)
    if (entry.isDirectory()) yield* files(path)
    else if (/\.(md|ts|js|py|sh|txt|json|yaml|yml|toml)$/.test(entry.name)) yield path
  }
}

test('Office Skill content names runtime paths through variables', () => {
  const offenders: string[] = []
  for (const file of files(officeSkillsRoot)) {
    const lines = readFileSync(file, 'utf8').split('\n')
    lines.forEach((line, index) => {
      for (const { pattern, use } of hostSpecific) {
        if (pattern.test(line)) offenders.push(`${relative(libraryRoot, file)}:${index + 1} use ${use}`)
      }
    })
  }
  expect(offenders).toEqual([])
})
