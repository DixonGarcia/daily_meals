// DailyMeals Network-First Offline Service Worker
// Caches recently visited read-only household views (/, /shopping_list, /dishes) and static assets
// so the menu and shopping list stay readable inside supermarkets or ferias with poor cell reception.

const CACHE_NAME = "dailymeals-v8";
const PRECACHE_URLS = [ "/", "/shopping_list", "/icon.png?v=2" ];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) => cache.addAll(PRECACHE_URLS).catch(() => {}))
  );
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((keys) =>
      Promise.all(keys.filter((key) => key !== CACHE_NAME).map((key) => caches.delete(key)))
    )
  );
  self.clients.claim();
});

self.addEventListener("fetch", (event) => {
  const request = event.request;
  if (request.method !== "GET") return;

  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  if (
    url.pathname.startsWith("/api/") ||
    url.pathname.startsWith("/session") ||
    url.pathname.startsWith("/settings") ||
    url.pathname.startsWith("/ai_chat") ||
    url.pathname.startsWith("/agent_runs") ||
    url.pathname.startsWith("/pantry") ||
    url.pathname.includes("/shopping_list/checkoffs")
  ) {
    return;
  }
  if (url.searchParams.has("source")) {
    event.respondWith(
      fetch(request).catch(() =>
        caches.match(url.pathname).then((cached) => cached || caches.match("/"))
      )
    );
    return;
  }

  event.respondWith(
    fetch(request)
      .then((response) => {
        if (response && response.status === 200 && response.type === "basic") {
          const clone = response.clone();
          caches.open(CACHE_NAME).then((cache) => cache.put(request, clone));
        }
        return response;
      })
      .catch(() => caches.match(request).then((cached) => cached || caches.match("/")))
  );
});
