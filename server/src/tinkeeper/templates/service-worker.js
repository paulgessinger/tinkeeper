// Shows a page of our own when the server does not answer. Nothing else is kept: what is at home
// changes all the time, and should not stay on the phone after signing out.
"use strict";

const CACHE = {{ ("offline-" ~ version)|tojson }};
const PAGE = "/offline";
const FILES = {{ files|tojson }};

self.addEventListener("install", (event) => {
  self.skipWaiting();
  event.waitUntil(caches.open(CACHE).then((cache) => cache.addAll([PAGE, ...FILES])));
});

async function start() {
  const names = await caches.keys();
  await Promise.all(names.filter((name) => name !== CACHE).map((name) => caches.delete(name)));
  // The page is asked for while this script is still starting.
  await self.registration.navigationPreload?.enable();
  await self.clients.claim();
}

self.addEventListener("activate", (event) => event.waitUntil(start()));

async function open(event) {
  try {
    return (await event.preloadResponse) ?? (await fetch(event.request));
  } catch {
    return (await caches.match(PAGE)) ?? Response.error();
  }
}

async function keep(request) {
  return (await caches.match(request)) ?? fetch(request);
}

self.addEventListener("fetch", (event) => {
  const { method, mode, url } = event.request;
  // Never forms. The server refuses those of other sites, by their Sec-Fetch-Site and Origin, and
  // those could say something else if they were sent from here.
  if (method !== "GET") {
    return;
  }
  if (mode === "navigate") {
    event.respondWith(open(event));
  } else if (FILES.includes(url.slice(self.location.origin.length))) {
    event.respondWith(keep(event.request));
  }
});
