// Independent of the Supabase module so a failed SDK download cannot hide the notice.
function updateConnectionStatus() {
  document.getElementById("connection-status").hidden = navigator.onLine;
}
window.addEventListener("online", updateConnectionStatus);
window.addEventListener("offline", updateConnectionStatus);
window.addEventListener("pageshow", updateConnectionStatus);
updateConnectionStatus();

// Reject offline actions before the network request starts. Only an explicit retry can submit them.
export async function liveFetch(input, init) {
  if (navigator.onLine === false) throw new TypeError("You’re offline. Reconnect and try again.");
  return fetch(input, { ...init, cache: "no-store" });
}

// Callers provide a deterministic order before adding the PostgREST range.
export async function readPages(query, current = () => true) {
  const rows = [];
  const pageSize = 500;
  for (let start = 0; current(); start += pageSize) {
    const {data, error} = await query(start, start + pageSize - 1);
    if (error) throw error;
    const page = data ?? [];
    rows.push(...page);
    if (page.length < pageSize) break;
  }
  return rows;
}
