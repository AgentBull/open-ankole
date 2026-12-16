import { defineCommand, type CrustCommandContext } from 'crustjs'
import { runCycles } from './cycles'
import { runSmells } from './smells'
import { runStructure } from './structure'
import type { CheckResult, ExitCode } from './types'
import { runUnused } from './unused'

const jsonFlags = {
  json: { type: 'boolean', description: 'Emit machine-readable JSON.', default: false, negatable: true }
} as const

const allFlags = {
  ...jsonFlags,
  skip: { type: 'string', description: 'Comma list of checks to skip, for example unused.' }
} as const

function emit(result: CheckResult, { flags, stdout, exitCode }: CrustCommandContext<[], typeof jsonFlags>): void {
  stdout(flags.json ? JSON.stringify(result.json, null, 2) : result.human)
  exitCode(result.exitCode)
}

/** Runs every gate and aggregates the exit code. */
async function runAll({
  flags,
  stdout,
  exitCode: setExitCode
}: CrustCommandContext<[], typeof allFlags>): Promise<void> {
  const skip = new Set(
    (flags.skip ?? '')
      .split(',')
      .map(value => value.trim())
      .filter(Boolean)
  )

  const gates: Array<{ name: string; run: () => CheckResult | Promise<CheckResult> }> = [
    { name: 'smells', run: () => runSmells() },
    { name: 'unused', run: () => runUnused() },
    { name: 'structure', run: () => runStructure() },
    { name: 'cycles', run: () => runCycles() }
  ]

  const results: Array<{ name: string; result: CheckResult }> = []
  for (const gate of gates) {
    if (skip.has(gate.name)) {
      continue
    }
    results.push({ name: gate.name, result: await gate.run() })
  }

  const exitCode = results.reduce<ExitCode>(
    (max, entry) => (entry.result.exitCode > max ? entry.result.exitCode : max),
    0
  )

  setExitCode(exitCode)
  if (flags.json) {
    stdout(
      JSON.stringify(
        {
          check: 'all',
          ok: exitCode === 0,
          exitCode,
          results: Object.fromEntries(results.map(entry => [entry.name, entry.result.json]))
        },
        null,
        2
      )
    )
    return
  }

  for (const entry of results) {
    if (!entry.result.ok) {
      stdout(`${entry.result.human}\n`)
    }
  }
  stdout('analyze summary')
  for (const entry of results) {
    stdout(`  ${entry.name.padEnd(12)} ${entry.result.summary}`)
  }
}

export function analyzeCommand() {
  return defineCommand(
    'analyze',
    {
      aliases: ['check'],
      description: 'Static repository checks for the Ankole monorepo.'
    },
    command =>
      command.add(
        defineCommand('smells', { description: 'Declared dependency-boundary gate.' }, child =>
          child.flags(jsonFlags).action(ctx => emit(runSmells(ctx.flags), ctx))
        ),
        defineCommand('unused', { description: 'Knip unused-file gate vs the owner/reason allowlist.' }, child =>
          child.flags(jsonFlags).action(async ctx => emit(await runUnused(ctx.flags), ctx))
        ),
        defineCommand('structure', { description: 'konsistent structural convention gate.' }, child =>
          child.flags(jsonFlags).action(async ctx => emit(await runStructure(ctx.flags), ctx))
        ),
        defineCommand('cycles', { description: 'Runtime-value import-cycle gate, target = 0.' }, child =>
          child
            .flags({
              ...jsonFlags,
              'include-tests': { type: 'boolean', description: 'Include test files.', default: false, negatable: true }
            })
            .action(ctx => emit(runCycles({ json: ctx.flags.json, includeTests: ctx.flags['include-tests'] }), ctx))
        ),
        defineCommand('all', { description: 'Run all gates and aggregate the exit code.' }, child =>
          child.flags(allFlags).action(runAll)
        )
      )
  )
}
