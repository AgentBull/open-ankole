import { afterEach, describe, expect, mock, test } from 'bun:test'
import { writeTextToClipboard } from '../src/lib/clipboard'

const originalNavigator = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
const originalDocument = Object.getOwnPropertyDescriptor(globalThis, 'document')

function restoreGlobals() {
  for (const [key, descriptor] of [
    ['navigator', originalNavigator],
    ['document', originalDocument]
  ] as const) {
    if (descriptor) Object.defineProperty(globalThis, key, descriptor)
    else Reflect.deleteProperty(globalThis, key)
  }
}

function createFakeDom({ execResult = true, insideDialog = false }: { execResult?: boolean; insideDialog?: boolean }) {
  const appended: Array<{ parent: string; value: string; focused: boolean; selected: boolean; removed: boolean }> = []
  let activeElement: Record<string, unknown> | null = null
  const execCalls: string[] = []
  const focusedBack: number[] = []
  const rangeClone = { id: 'saved-range' }
  const restoredRanges: unknown[] = []

  const makeContainer = (name: string) => ({
    name,
    appendChild(node: { value: string }) {
      const record = { parent: name, value: node.value, focused: false, selected: false, removed: false }
      appended.push(record)
      ;(node as unknown as { __record: typeof record }).__record = record
      return node
    }
  })

  const body = makeContainer('body')
  const dialog = makeContainer('dialog')
  const previousFocus = Object.assign(Object.create(globalThis.HTMLElement?.prototype ?? Object.prototype), {
    isConnected: true,
    closest: (selector: string) => (insideDialog && selector.includes('dialog') ? dialog : null),
    focus: () => focusedBack.push(1)
  })
  activeElement = previousFocus

  const selection = {
    rangeCount: 1,
    getRangeAt: () => ({ cloneRange: () => rangeClone }),
    removeAllRanges: () => {
      restoredRanges.length = 0
    },
    addRange: (range: unknown) => restoredRanges.push(range)
  }

  const fakeDocument = {
    body,
    activeElement,
    getSelection: () => selection,
    createElement(tag: string) {
      expect(tag).toBe('textarea')
      const node = {
        value: '',
        tabIndex: 0,
        style: {} as Record<string, string>,
        __record: undefined as (typeof appended)[number] | undefined,
        setAttribute() {},
        focus() {
          if (this.__record) this.__record.focused = true
        },
        select() {
          if (this.__record) this.__record.selected = true
        },
        setSelectionRange() {},
        remove() {
          if (this.__record) this.__record.removed = true
        }
      }
      return node
    },
    execCommand(command: string) {
      execCalls.push(command)
      return execResult
    }
  }

  Object.defineProperty(globalThis, 'document', { configurable: true, value: fakeDocument })
  return { appended, execCalls, focusedBack, restoredRanges, rangeClone }
}

afterEach(restoreGlobals)

describe('clipboard helpers', () => {
  test('uses navigator.clipboard.writeText when available', async () => {
    const writeText = mock(async (_value: string) => {})
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: { clipboard: { writeText } }
    })

    await writeTextToClipboard('https://open-ankole.test/console/brain/objects/1')
    expect(writeText).toHaveBeenCalledWith('https://open-ankole.test/console/brain/objects/1')
  })

  test('falls back to document.execCommand copy when navigator.clipboard is absent (plain HTTP)', async () => {
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: {}
    })
    const dom = createFakeDom({ execResult: true, insideDialog: true })

    await writeTextToClipboard('copied on http')

    expect(dom.execCalls).toEqual(['copy'])
    expect(dom.appended).toEqual([
      { parent: 'dialog', value: 'copied on http', focused: true, selected: true, removed: true }
    ])
    expect(dom.restoredRanges).toEqual([dom.rangeClone])
  })

  test('falls back to execCommand when navigator.clipboard.writeText rejects, and rethrows original error if fallback fails', async () => {
    const denied = new Error('NotAllowedError')
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: { clipboard: { writeText: async () => Promise.reject(denied) } }
    })
    const okDom = createFakeDom({ execResult: true })
    await writeTextToClipboard('fallback works')
    expect(okDom.execCalls).toEqual(['copy'])

    createFakeDom({ execResult: false })
    await expect(writeTextToClipboard('both fail')).rejects.toBe(denied)
  })

  test('throws a clear error when neither Clipboard API nor execCommand is available', async () => {
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: {} })
    Object.defineProperty(globalThis, 'document', { configurable: true, value: undefined })

    await expect(writeTextToClipboard('no clipboard')).rejects.toThrow('Clipboard is unavailable')
  })
})
