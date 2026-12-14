import data from '../load.json' with { type: 'json' }

export { data }
export const format = (v, digits = 0) =>
  v.toLocaleString('en-US', { maximumFractionDigits: digits })
export const handlerNames = { hello: 'Greeting', scores: 'Dictionary' }
export const observed = (row) => row.rps >= row.offered * 0.98

// Use a measured step with the same connection count. The recorded
// throughput can fall short of the target when the generator queues work.
export function capacity(rows, peak, reserve) {
  if (!Number.isSafeInteger(peak) || peak < 1)
    return { error: 'Enter a positive whole number of requests per second.' }
  const sample = rows.find((row) => row.offered >= peak)
  if (!sample)
    return {
      error:
        'This run ends at ' +
        format(rows.at(-1).offered) +
        ' requests/s. A higher rate needs another measurement.',
    }
  if (!observed(sample))
    return {
      sample,
      error: 'The server fell behind at this step. Try a lower peak or another connection count.',
    }
  const demand = (peak * sample.cpuUs) / 10000
  const budget = 100 - reserve
  return { sample, demand, budget, fits: demand <= budget }
}
