// What makes the pages feel like an app on a phone. All of them work without it.
"use strict";

// In the app only what is shown when there is no connection, see templates/service-worker.js.
navigator.serviceWorker?.register("/service-worker.js").catch(() => {});

// Back goes to the page that somebody came from, where it was scrolled to and with its filter, and
// not to a new one. Forms in between are left out. Without this, or if there is no such page, the
// link leads to the page above this one.
const TABS = ["/", "/history", "/settings"];
const back = document.querySelector("a.back");

function pageBefore() {
  const { currentEntry, entries } = window.navigation ?? {};
  if (!currentEntry || !entries) {
    return undefined;
  }
  // What is directly below a tab can be opened from the others as well, and from the products.
  const above = back.pathname === "/" ? [...TABS, "/products"] : [back.pathname];
  return window.navigation
    .entries()
    .slice(0, currentEntry.index)
    .findLast((entry) => entry.url && above.includes(new URL(entry.url).pathname));
}

back?.addEventListener("click", (event) => {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
    return;
  }
  const entry = pageBefore();
  if (entry) {
    event.preventDefault();
    window.navigation.traverseTo(entry.key).finished.catch(() => {});
  }
});

// Opened from the home screen there is no button to load a page again, and the phone keeps it for
// days. So this happens when somebody comes back to it.
const OLD = 60_000;
let hiddenSince = 0;

function refresh() {
  const isBusy = document.activeElement?.matches("input, select") || document.querySelector(":popover-open");
  if ("refreshes" in document.body.dataset && navigator.onLine && !isBusy) {
    location.reload();
  }
}

document.addEventListener("visibilitychange", () => {
  if (document.hidden) {
    hiddenSince = Date.now();
  } else if (Date.now() - hiddenSince > OLD) {
    refresh();
  }
});

// Back from the browser's memory, which has the numbers from before.
window.addEventListener("pageshow", (event) => event.persisted && refresh());

// What comes in pieces, such as eggs, is mostly taken out one by one. Only until somebody has
// decided that.
const asks = document.querySelector('.product-form [name="asks_for_amount"]');
let isDecided = false;
asks?.addEventListener("change", () => (isDecided = true));
document.querySelector('.product-form [name="size_unit"]')?.addEventListener("change", (event) => {
  if (asks && !isDecided) {
    asks.checked = event.target.value === "pieces";
  }
});
