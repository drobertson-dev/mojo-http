// Linux cgroup v2, in MiB. The diagram uses multiples of 4 MiB, so both
// divisions are exact. See automatic_budget in mojo_http/platform/memory.mojo.
export function containerBudget(limit, baseline) {
  const available = limit - baseline
  const reserve = Math.max(available / 4, Math.min(256, available / 2))
  return { reserve, threshold: limit - reserve, room: available - reserve }
}
