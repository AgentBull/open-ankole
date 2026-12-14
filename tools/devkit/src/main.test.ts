import { describe, expect, test } from 'bun:test'
import { fileURLToPath } from 'node:url'

function kit(...args: string[]) {
  const entrypoint = fileURLToPath(new URL('./main.ts', import.meta.url))
  return Bun.spawnSync([process.execPath, entrypoint, ...args], { stdin: 'ignore', stdout: 'pipe', stderr: 'pipe' })
}

describe('kit', () => {
  test('prints the suggestion and parent help together on stdout for an unknown command', () => {
    const result = kit('check', 'cyces')
    expect(result.exitCode).not.toBe(0)
    expect(result.stdout.toString()).toContain('Did you mean "cycles"?')
    expect(result.stdout.toString()).toContain('bun kit analyze')
    expect(result.stderr.toString()).toBe('')
  })

  test('lets --no-json override --json on the analysis alias', () => {
    const result = kit('check', 'all', '--skip', 'smells,unused,structure,cycles', '--json', '--no-json')
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString()).toBe('analyze summary\n')
    expect(result.stderr.toString()).toBe('')
  })
})
