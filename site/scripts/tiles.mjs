// Cut the same vector drawing into individually addressable image tiles.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { columns, rows, tiles } from '../app/utils/race.js'

const art = readFileSync(new URL('../public/race.svg', import.meta.url), 'utf8')
const folder = new URL('../../build/tiles/', import.meta.url)
const edge = 30
const viewBox = `viewBox="0 0 ${columns * edge} ${rows * edge}"`
if (!art.includes(viewBox)) throw new Error('Adjust the viewBox to the tile dimensions')
mkdirSync(folder, { recursive: true })
for (let id = 0; id < tiles; id++) {
  const x = (id % columns) * edge
  const y = Math.floor(id / columns) * edge
  const tile = art.replace(
    viewBox,
    `width="${edge}" height="${edge}" viewBox="${x} ${y} ${edge} ${edge}"`,
  )
  writeFileSync(new URL(id + '.svg', folder), tile)
}
