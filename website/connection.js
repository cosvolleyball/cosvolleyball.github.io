// Independent of the Supabase module so a failed SDK download cannot hide the notice.
function updateConnectionStatus() {
  document.getElementById("connection-status").hidden = navigator.onLine;
}
window.addEventListener("online", updateConnectionStatus);
window.addEventListener("offline", updateConnectionStatus);
window.addEventListener("pageshow", updateConnectionStatus);
updateConnectionStatus();
