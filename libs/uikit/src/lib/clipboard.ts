function copyTextViaExecCommand(text: string): boolean {
  if (typeof document === 'undefined' || !document.body || typeof document.execCommand !== 'function') {
    return false
  }
  const active = document.activeElement
  const previousFocus = active && typeof (active as HTMLElement).focus === 'function' ? (active as HTMLElement) : null
  const selection = typeof document.getSelection === 'function' ? document.getSelection() : null
  const savedRanges =
    selection && selection.rangeCount > 0
      ? Array.from({ length: selection.rangeCount }, (_, index) => selection.getRangeAt(index).cloneRange())
      : []
  const container =
    (typeof previousFocus?.closest === 'function' ? previousFocus.closest('dialog, [role="dialog"]') : null) ??
    document.body
  const textarea = document.createElement('textarea')
  textarea.value = text
  textarea.setAttribute('readonly', '')
  textarea.setAttribute('aria-hidden', 'true')
  textarea.tabIndex = -1
  textarea.style.position = 'fixed'
  textarea.style.top = '0'
  textarea.style.left = '0'
  textarea.style.width = '1px'
  textarea.style.height = '1px'
  textarea.style.opacity = '0'
  textarea.style.pointerEvents = 'none'
  container.appendChild(textarea)
  try {
    textarea.focus({ preventScroll: true })
    textarea.select()
    textarea.setSelectionRange(0, text.length)
    return document.execCommand('copy')
  } catch {
    return false
  } finally {
    textarea.remove()
    if (previousFocus && previousFocus.isConnected) {
      previousFocus.focus({ preventScroll: true })
    }
    if (selection && savedRanges.length > 0) {
      selection.removeAllRanges()
      for (const range of savedRanges) selection.addRange(range)
    }
  }
}

/**
 * Copies plain text to the clipboard, falling back to `document.execCommand('copy')` on plain-HTTP
 * origins where `navigator.clipboard` is unavailable.
 */
export async function writeTextToClipboard(text: string): Promise<void> {
  const clipboard = typeof navigator !== 'undefined' ? navigator.clipboard : undefined
  if (typeof clipboard?.writeText === 'function') {
    try {
      await clipboard.writeText(text)
      return
    } catch (error) {
      if (copyTextViaExecCommand(text)) return
      throw error
    }
  }
  if (copyTextViaExecCommand(text)) return
  throw new Error('Clipboard is unavailable in this browser context.')
}
