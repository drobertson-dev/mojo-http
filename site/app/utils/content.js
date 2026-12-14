// Markdown is prerendered, so handle internal links and copy buttons by
// delegation while leaving normal browser behaviour intact for modified clicks.
export async function contentClick(event) {
  const copy = event.target.closest('button[data-copy]')
  if (copy) {
    try {
      await navigator.clipboard.writeText(
        copy.closest('.snippet').querySelector('code').textContent,
      )
      copy.textContent = 'Copied'
    } catch {
      copy.textContent = 'Select text to copy'
    }
    setTimeout(() => (copy.textContent = 'Copy'), 1900)
    return
  }
  const a = event.target.closest('a')
  if (
    !a ||
    a.origin !== location.origin ||
    event.metaKey ||
    event.ctrlKey ||
    event.altKey ||
    event.shiftKey ||
    event.button !== 0
  )
    return
  event.preventDefault()
  await navigateTo(a.pathname + a.search + a.hash)
}
const pages = import.meta.glob('../generated/*.json')
export function readPage(slug) {
  return useAsyncData(slug, async () => (await pages['../generated/' + slug + '.json']()).default)
}
