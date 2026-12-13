"use strict";

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));

self.addEventListener("push", (event) => {
  let data = { title: "MacAwake", body: "", tag: "macawake" };
  try {
    data = { ...data, ...event.data.json() };
  } catch (error) {
    // Keep the defaults if the payload isn't JSON.
  }
  event.waitUntil(self.registration.showNotification(data.title, { body: data.body, tag: data.tag, renotify: true }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(
    self.clients.matchAll({ type: "window" }).then((windows) =>
      windows.length ? windows[0].focus() : self.clients.openWindow("./")));
});
